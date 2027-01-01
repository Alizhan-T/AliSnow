import AppKit
import Metal
import MetalKit
import simd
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

    func testPrereleaseBuildsCanCheckForUpdates() throws {
        // Pre-release builds carry the suffix in CFBundleShortVersionString (see release.yml / build-dmg.sh).
        XCTAssertEqual(try ReleaseChecker.availableVersion(current: "1.4.0-beta.1", latest: "v1.4.0"), "v1.4.0")
        XCTAssertEqual(try ReleaseChecker.availableVersion(current: "1.3.3-rc.2", latest: "v1.4.0"), "v1.4.0")
        XCTAssertNil(try ReleaseChecker.availableVersion(current: "1.4.0-beta.1", latest: "v1.3.3"))
        XCTAssertNil(try ReleaseChecker.availableVersion(current: "1.4.0", latest: "v1.4.0-beta.2"))
        XCTAssertNil(try ReleaseChecker.availableVersion(current: "1.4.0+build.7", latest: "v1.4.0"))
        XCTAssertThrowsError(try ReleaseChecker.availableVersion(current: "1.4.0-", latest: "v1.4.0"))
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

    func testSantaOnlyRunsInSnowAndBlizzardModesAndResetsCleanly() {
        for mode in WeatherMode.allCases {
            let expected = (mode == .snow || mode == .blizzard)
            XCTAssertEqual(mode.supportsSantaPlow, expected, "Unexpected supportsSantaPlow for \(mode)")
        }

        var plow = SantaPlowState()
        plow.summon(viewportWidth: 1200, scale: 2, direction: 1)
        XCTAssertTrue(plow.isActive)
        plow.reset()
        XCTAssertFalse(plow.isActive)

        // With supportsAccumulation == false (non-snow modes), auto-trigger must never dispatch Santa.
        plow.cooldownRemaining = 0
        let step = plow.step(
            deltaTime: 1.0 / 30.0,
            viewportWidth: 1200,
            scale: 2,
            autoEnabled: false,
            peakDrift: 0.9,
            supportsAccumulation: false
        )
        XCTAssertFalse(step.isActive)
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

    func testSmallFinderFoldersKeepTheirCapsAcrossEnumerationOrder() {
        let display = ScreenDisplaySnapshot(screenFrame: CGRect(x: 0, y: 0, width: 800, height: 600), primaryScreenHeight: 600, backingScale: 2)
        let frame = CGRect(x: 40, y: 24, width: 16, height: 16)
        let folder = DesktopIcon(frame: frame, identity: "file:///Desktop/Foo", isImage: true)
        let moved = DesktopIcon(frame: frame.offsetBy(dx: 50, dy: 5), identity: "file:///Desktop/Foo", isImage: true)
        let other = DesktopIcon(frame: frame.offsetBy(dx: 100, dy: 0), identity: "file:///Desktop/Bar", isImage: true)
        func scan(_ icons: [DesktopIcon]) -> [TrackedObstacle] {
            DesktopObstacleScanner.scanObstacles(for: display, includeDesktopFolders: true, includeWindowTops: false,
                                                  ownProcessID: 0, cachedFolderRects: icons, cachedWindows: [])
        }
        XCTAssertEqual(scan([folder, other]).map(\.id), [folder.id, other.id])
        XCTAssertEqual(scan([other, moved]).map(\.id), [other.id, folder.id])
        XCTAssertEqual(scan([folder]).first?.rect.bounds.x, 80)
    }

    private func shaderLibrary(on device: MTLDevice) throws -> MTLLibrary {
        if let library = device.makeDefaultLibrary() { return library }
        let url = try XCTUnwrap(Bundle.main.url(forResource: "SnowShaders", withExtension: "metal"))
        return try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
    }

    func testWindowCollisionFlagInCompiledKernel() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let library = try shaderLibrary(on: device)
        let function = try XCTUnwrap(library.makeFunction(name: "updateWeather"))
        let pipeline = try device.makeComputePipelineState(function: function)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let particle = WeatherParticle(position: SIMD2<Float>(350, 99), velocity: SIMD2<Float>(0, 100),
                                       size: 3, depth: 1, phase: 0, alpha: 1, rotation: 0, spinSpeed: 0,
                                       colorVariant: 0, splashTimer: 0)
        let cases: [(kind: Float, enabled: UInt32, lands: Bool)] = [(0, 0, false), (0, 1, true), (1, 0, true)]
        for (kind, enabled, lands) in cases {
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
            var bounds = ObstacleRect(bounds: SIMD4<Float>(0, 100, 800, 300), kind: kind)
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
            XCTAssertEqual(cap.contents().load(as: UInt32.self) > 0, lands)
        }
    }

    func testLocalSnowStrokeClearsOnlyNearbyFloorAndCapBins() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let library = try shaderLibrary(on: device)
        let pipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "smoothAccumulation")))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let bins = 64, stride = 128
        for scale: Float in [1, 2] {
            var uniforms = WeatherUniforms(
                viewportSize: SIMD2<Float>(640, 600) * scale, mousePosition: SIMD2<Float>(360, 554) * scale,
                prevMousePosition: SIMD2<Float>(200, 554) * scale, mouseVelocity: .zero, deltaTime: 1.0 / 30,
                time: 1, windStrength: 0, cursorRadius: 18 * scale, cursorEnabled: 1, backingScale: scale,
                lightningFlash: 0, accumulationEnabled: 1, eyeComfort: 0, readingFocusStrength: 0, motionScale: 1,
                contrastSoftness: 0, santaActive: 0, santaCenterX: 0, santaDirection: 1, windowTopsEnabled: 1,
                debrisCount: 0, particleCount: 0, weatherMode: 0, obstacleCount: 2, heightmapBins: UInt32(bins),
                capStride: UInt32(stride), capWorkWidth: UInt32(bins))
            let obstacles = [Float(150), 554].map { y in
                ObstacleRect(bounds: SIMD4<Float>(0, y, 640, 40) * scale, kind: 1, capBins: UInt32(bins))
            }
            let encoderBuffers = try [bins, bins, 2 * stride, 2 * stride].enumerated().map { index, count in
                let bits = index.isMultiple(of: 2) ? UInt32(100_000) : Float(1).bitPattern
                return try XCTUnwrap(device.makeBuffer(bytes: Array(repeating: bits, count: count), length: count * 4, options: .storageModeShared))
            }
            let geometry = try XCTUnwrap(device.makeBuffer(bytes: obstacles, length: obstacles.count * MemoryLayout<ObstacleRect>.stride, options: .storageModeShared))
            let commands = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(commands.makeComputeCommandEncoder())
            encoder.setComputePipelineState(pipeline)
            for (index, buffer) in encoderBuffers.enumerated() { encoder.setBuffer(buffer, offset: 0, index: index) }
            encoder.setBuffer(geometry, offset: 0, index: 4)
            encoder.setBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 5)
            encoder.dispatchThreads(.init(width: 2 * bins, height: 1, depth: 1), threadsPerThreadgroup: .init(width: 32, height: 1, depth: 1))
            encoder.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            XCTAssertNil(commands.error)
            let floor = encoderBuffers[0].contents().assumingMemoryBound(to: UInt32.self)
            let caps = encoderBuffers[2].contents().assumingMemoryBound(to: UInt32.self)
            for x in [20, 28, 35] {
                XCTAssertLessThan(floor[x], 500)
                XCTAssertEqual(caps[stride + x], 0)
                XCTAssertGreaterThan(caps[x], 98_000)
            }
            for x in [10, 40, 54] {
                XCTAssertGreaterThan(floor[x], 98_000)
                XCTAssertGreaterThan(caps[stride + x], 98_000)
            }
        }
    }

    // MARK: - Cursor Snowflake

    func testSnowflakeUniformsMatchShaderLayout() {
        // float4 x3 (48) + float2 x3 (24) + float x6 (24) = 96 bytes, already a multiple of
        // the 16-byte alignment, exactly like the Metal struct.
        XCTAssertEqual(MemoryLayout<SnowflakeUniforms>.stride, 96)
        XCTAssertEqual(MemoryLayout<SnowflakeUniforms>.offset(of: \.viewportSize), 48)
        XCTAssertEqual(MemoryLayout<SnowflakeUniforms>.offset(of: \.radius), 72)
        XCTAssertEqual(MemoryLayout<SnowflakeUniforms>.offset(of: \.seed), 92)
    }

    func testSnowflakeAppearsNextToPointerAndFollowsIt() {
        var flake = CursorSnowflakeState()
        let scale: Float = 2
        let offset = CursorSnowflakeState.restOffsetPoints * scale
        XCTAssertFalse(flake.isVisible)

        flake.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: scale)
        XCTAssertTrue(flake.isVisible)
        XCTAssertEqual(flake.position.x, 100 + offset.x, accuracy: 0.5)
        XCTAssertEqual(flake.position.y, 100 + offset.y, accuracy: 0.5)

        // Pointer jumps right: the flake flies after it and settles at the offset.
        let cursor = SIMD2<Float>(700, 100)
        var maxSpeed: Float = 0
        for _ in 0..<180 {
            flake.step(cursor: cursor, deltaTime: 1.0 / 60.0, scale: scale)
            maxSpeed = max(maxSpeed, simd_length(flake.velocity))
        }
        XCTAssertLessThanOrEqual(maxSpeed, CursorSnowflakeState.maxSpeedPoints * scale + 0.01)
        XCTAssertEqual(flake.position.x, cursor.x + offset.x, accuracy: 1)
        XCTAssertEqual(flake.position.y, cursor.y + offset.y, accuracy: 1)
        XCTAssertLessThan(simd_length(flake.velocity), 5)
        XCTAssertEqual(flake.visibility, 1, accuracy: 0.0001)
    }

    func testSnowflakeLeansIntoMotionAndSpins() {
        let normal = SIMD3<Float>(0, 0, 1)

        // Calm motion has no idle wobble, so the lean shows only the direction of travel.
        var right = CursorSnowflakeState()
        right.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: 1, motionScale: 0.5)
        for _ in 0..<10 { right.step(cursor: SIMD2(700, 100), deltaTime: 1.0 / 60.0, scale: 1, motionScale: 0.5) }
        let leanRight = right.orientation.act(normal)
        XCTAssertGreaterThan(leanRight.x, 0.05)
        XCTAssertEqual(leanRight.y, 0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(simd_length(right.tilt), CursorSnowflakeState.maxTilt + 0.001)

        var down = CursorSnowflakeState()
        down.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: 1, motionScale: 0.5)
        for _ in 0..<10 { down.step(cursor: SIMD2(100, 700), deltaTime: 1.0 / 60.0, scale: 1, motionScale: 0.5) }
        let leanDown = down.orientation.act(normal)
        XCTAssertGreaterThan(leanDown.y, 0.05)
        XCTAssertEqual(leanDown.x, 0, accuracy: 0.001)

        // At rest it keeps slowly spinning and the rotation stays a pure rotation.
        var idle = CursorSnowflakeState()
        idle.step(cursor: SIMD2(300, 300), deltaTime: 1.0 / 60.0, scale: 2)
        let startSpin = idle.spin
        for _ in 0..<30 { idle.step(cursor: SIMD2(300, 300), deltaTime: 1.0 / 60.0, scale: 2) }
        XCTAssertNotEqual(idle.spin, startSpin)
        for i in 0..<2000 {
            idle.step(cursor: SIMD2(Float(i % 2) * 900, 300), deltaTime: 1.0 / 60.0, scale: 2)
        }
        XCTAssertEqual(simd_length(idle.orientation.vector), 1, accuracy: 0.0001)
        let u = idle.uniforms(viewportSize: SIMD2(1000, 800), scale: 2, contrastSoftness: 0, time: 0)
        XCTAssertEqual(simd_length(SIMD3(u.bodyFromView0.x, u.bodyFromView0.y, u.bodyFromView0.z)), 1, accuracy: 0.001)
        XCTAssertLessThanOrEqual(simd_length(idle.tilt), CursorSnowflakeState.maxTilt + 0.3)
    }

    func testSnowflakeShedsDustOnlyWhileFlyingFast() {
        var flake = CursorSnowflakeState()
        flake.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: 2)
        XCTAssertEqual(flake.dustToShed(deltaTime: 1.0 / 60.0, scale: 2), 0, "A resting flake sheds nothing")

        var dust = 0
        for _ in 0..<20 {
            flake.step(cursor: SIMD2(1500, 100), deltaTime: 1.0 / 60.0, scale: 2)
            dust += flake.dustToShed(deltaTime: 1.0 / 60.0, scale: 2)
        }
        XCTAssertGreaterThan(dust, 3)
        XCTAssertLessThanOrEqual(dust, 20 * 4)
        // Dust drifts off behind the flake (it flies right, so to its left).
        XCTAssertLessThan(flake.dustOrigin(scale: 2).x, flake.position.x)

        var calm = CursorSnowflakeState()
        calm.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: 2, motionScale: 0.5)
        var calmDust = 0
        for _ in 0..<20 {
            calm.step(cursor: SIMD2(1500, 100), deltaTime: 1.0 / 60.0, scale: 2, motionScale: 0.5)
            calmDust += calm.dustToShed(deltaTime: 1.0 / 60.0, scale: 2, motionScale: 0.5)
        }
        XCTAssertEqual(calmDust, 0, "Calm motion keeps the screen still")
        XCTAssertEqual(calm.bobOffset(scale: 2, motionScale: 0.5), .zero)
    }

    func testSnowflakeRemainsLivelyUnderDefaultEyeComfortAndCalmsForReduceMotion() {
        let daytime = ComfortEnvironment(hourOfDay: 14, displayBrightness: 0.8, reduceMotion: false, lowPowerMode: false)
        let defaultComfort = ComfortPolicy.evaluate(
            comfortModeEnabled: true,
            userEyeComfort: 0.35,
            autoComfortEnabled: true,
            environment: daytime
        )
        let defaultMotion = Float(defaultComfort.motionScale)
        XCTAssertGreaterThanOrEqual(defaultMotion, CursorSnowflakeState.calmMotionThreshold)

        var defaultFlake = CursorSnowflakeState()
        defaultFlake.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: 2, motionScale: defaultMotion)
        var dust = 0
        for _ in 0..<20 {
            defaultFlake.step(cursor: SIMD2(1500, 100), deltaTime: 1.0 / 60.0, scale: 2, motionScale: defaultMotion)
            dust += defaultFlake.dustToShed(deltaTime: 1.0 / 60.0, scale: 2, motionScale: defaultMotion)
        }
        XCTAssertGreaterThan(dust, 0, "Default Eye Comfort should still shed snow dust while flying fast")
        XCTAssertNotEqual(defaultFlake.bobOffset(scale: 2, motionScale: defaultMotion).y, 0)

        let reduceMotionEnv = ComfortEnvironment(hourOfDay: 14, displayBrightness: 0.8, reduceMotion: true, lowPowerMode: false)
        let reducedComfort = ComfortPolicy.evaluate(
            comfortModeEnabled: false,
            userEyeComfort: 0,
            autoComfortEnabled: true,
            environment: reduceMotionEnv
        )
        let reducedMotion = Float(reducedComfort.motionScale)
        XCTAssertLessThan(reducedMotion, CursorSnowflakeState.calmMotionThreshold)

        var reducedFlake = CursorSnowflakeState()
        reducedFlake.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: 2, motionScale: reducedMotion)
        var reducedDust = 0
        for _ in 0..<20 {
            reducedFlake.step(cursor: SIMD2(1500, 100), deltaTime: 1.0 / 60.0, scale: 2, motionScale: reducedMotion)
            reducedDust += reducedFlake.dustToShed(deltaTime: 1.0 / 60.0, scale: 2, motionScale: reducedMotion)
        }
        XCTAssertEqual(reducedDust, 0)
        XCTAssertEqual(reducedFlake.bobOffset(scale: 2, motionScale: reducedMotion), .zero)
    }

    func testSnowflakeCalmMotionDoesNotOvershoot() {
        var flake = CursorSnowflakeState()
        flake.step(cursor: SIMD2(0, 0), deltaTime: 1.0 / 60.0, scale: 1, motionScale: 0.5)
        let targetX = 500 + CursorSnowflakeState.restOffsetPoints.x
        var furthest: Float = 0
        for _ in 0..<240 {
            flake.step(cursor: SIMD2(500, 0), deltaTime: 1.0 / 60.0, scale: 1, motionScale: 0.5)
            furthest = max(furthest, flake.position.x)
        }
        XCTAssertLessThanOrEqual(furthest, targetX + 0.5)
    }

    func testSnowflakeFadesWhenPointerLeavesDisplayAndReappearsAtPointer() {
        var flake = CursorSnowflakeState()
        flake.step(cursor: SIMD2(50, 50), deltaTime: 1.0 / 60.0, scale: 1)
        for _ in 0..<30 { flake.step(cursor: SIMD2(50, 50), deltaTime: 1.0 / 60.0, scale: 1) }
        for _ in 0..<30 { flake.step(cursor: nil, deltaTime: 1.0 / 60.0, scale: 1) }
        XCTAssertFalse(flake.isVisible)

        flake.step(cursor: SIMD2(900, 600), deltaTime: 1.0 / 60.0, scale: 1)
        XCTAssertTrue(flake.isVisible)
        XCTAssertEqual(flake.position.x, 900 + CursorSnowflakeState.restOffsetPoints.x, accuracy: 0.5)
    }

    func testSnowflakeHandlesZeroAndHugeFrameTimes() {
        var flake = CursorSnowflakeState()
        flake.step(cursor: SIMD2(10, 10), deltaTime: 0, scale: 2)
        XCTAssertFalse(flake.isVisible)
        flake.step(cursor: SIMD2(10, 10), deltaTime: 1.0 / 60.0, scale: 2)
        flake.step(cursor: SIMD2(3000, 2000), deltaTime: 5, scale: 2)
        XCTAssertTrue(flake.position.x.isFinite && flake.position.y.isFinite)
        XCTAssertTrue(flake.orientation.vector.x.isFinite && flake.orientation.vector.w.isFinite)
    }

    @MainActor
    func testSnowflakeSettingDefaultsOffAndPersists() {
        let suiteName = "com.alisnow.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults, syncLaunchAtLogin: false)
        XCTAssertFalse(settings.cursorSnowflakeEnabled)
        settings.cursorSnowflakeEnabled = true
        XCTAssertTrue(AppSettings(defaults: defaults, syncLaunchAtLogin: false).cursorSnowflakeEnabled)
        settings.resetDefaults()
        XCTAssertFalse(settings.cursorSnowflakeEnabled)
    }

    func testFadingOutObstaclesIgnoreCollisionsAndClearCapsInCompiledKernels() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let library = try shaderLibrary(on: device)
        let updatePipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "updateWeather")))
        let smoothPipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "smoothAccumulation")))
        let queue = try XCTUnwrap(device.makeCommandQueue())

        // 1. updateWeather must ignore obstacles whose weight has faded below 0.5.
        let particle = WeatherParticle(
            position: SIMD2<Float>(350, 99), velocity: SIMD2<Float>(0, 100),
            size: 3, depth: 1, phase: 0, alpha: 1, rotation: 0, spinSpeed: 0,
            colorVariant: 0, splashTimer: 0
        )
        var updateUniforms = WeatherUniforms(
            viewportSize: .init(800, 600), mousePosition: .zero, prevMousePosition: .zero, mouseVelocity: .zero,
            deltaTime: 1.0 / 60, time: 1, windStrength: 0, cursorRadius: 0, cursorEnabled: 0, backingScale: 1,
            lightningFlash: 0, accumulationEnabled: 1, eyeComfort: 0, readingFocusStrength: 1, motionScale: 1,
            contrastSoftness: 0, santaActive: 0, santaCenterX: 0, santaDirection: 1, windowTopsEnabled: 1,
            debrisCount: 0, particleCount: 1, weatherMode: 0, obstacleCount: 1, heightmapBins: 1
        )
        var fadingObstacle = ObstacleRect(bounds: SIMD4<Float>(0, 100, 800, 300), kind: 0, weight: 0.35)
        let particleBuf = try XCTUnwrap(device.makeBuffer(bytes: [particle], length: MemoryLayout<WeatherParticle>.stride, options: .storageModeShared))
        let floorBuf = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
        let capBuf = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
        let smoothFloorBuf = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
        memset(floorBuf.contents(), 0, 4)
        memset(capBuf.contents(), 0, 4)
        memset(smoothFloorBuf.contents(), 0, 4)

        let cmd1 = try XCTUnwrap(queue.makeCommandBuffer())
        let enc1 = try XCTUnwrap(cmd1.makeComputeCommandEncoder())
        enc1.setComputePipelineState(updatePipeline)
        enc1.setBuffer(particleBuf, offset: 0, index: 0)
        enc1.setBytes(&updateUniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
        enc1.setBytes(&fadingObstacle, length: MemoryLayout<ObstacleRect>.stride, index: 2)
        enc1.setBuffer(floorBuf, offset: 0, index: 3)
        enc1.setBuffer(capBuf, offset: 0, index: 4)
        enc1.setBuffer(smoothFloorBuf, offset: 0, index: 5)
        let one = MTLSize(width: 1, height: 1, depth: 1)
        enc1.dispatchThreads(one, threadsPerThreadgroup: one)
        enc1.endEncoding()
        cmd1.commit()
        cmd1.waitUntilCompleted()
        XCTAssertNil(cmd1.error)
        XCTAssertEqual(capBuf.contents().load(as: UInt32.self), 0, "Fading-out window should not catch particles")

        // 2. smoothAccumulation must zero caps for obstacles with weight < 0.5 while keeping active caps intact.
        let bins = 4
        let stride = 4
        var smoothUniforms = WeatherUniforms(
            viewportSize: .init(800, 600), mousePosition: .init(-1000, -1000), prevMousePosition: .init(-1000, -1000),
            mouseVelocity: .zero, deltaTime: 1.0 / 60, time: 1, windStrength: 0, cursorRadius: 18, cursorEnabled: 0,
            backingScale: 1, lightningFlash: 0, accumulationEnabled: 1, eyeComfort: 0, readingFocusStrength: 0,
            motionScale: 1, contrastSoftness: 0, santaActive: 0, santaCenterX: 0, santaDirection: 1, windowTopsEnabled: 1,
            debrisCount: 0, particleCount: 0, weatherMode: 0, obstacleCount: 2, heightmapBins: UInt32(bins),
            capStride: UInt32(stride), capWorkWidth: UInt32(bins)
        )
        let obstacles = [
            ObstacleRect(bounds: SIMD4<Float>(0, 100, 400, 200), kind: 0, weight: 0.35, capBins: UInt32(bins)),
            ObstacleRect(bounds: SIMD4<Float>(0, 320, 400, 200), kind: 0, weight: 1.0, capBins: UInt32(bins))
        ]
        let rawCaps = try XCTUnwrap(device.makeBuffer(
            bytes: Array(repeating: UInt32(80_000), count: 2 * stride),
            length: 2 * stride * 4,
            options: .storageModeShared
        ))
        let smoothCaps = try XCTUnwrap(device.makeBuffer(
            bytes: Array(repeating: Float(0.8), count: 2 * stride),
            length: 2 * stride * 4,
            options: .storageModeShared
        ))
        let bottomRaw = try XCTUnwrap(device.makeBuffer(length: bins * 4, options: .storageModeShared))
        let bottomSmooth = try XCTUnwrap(device.makeBuffer(length: bins * 4, options: .storageModeShared))
        memset(bottomRaw.contents(), 0, bins * 4)
        memset(bottomSmooth.contents(), 0, bins * 4)
        let obsBuf = try XCTUnwrap(device.makeBuffer(
            bytes: obstacles,
            length: obstacles.count * MemoryLayout<ObstacleRect>.stride,
            options: .storageModeShared
        ))

        let cmd2 = try XCTUnwrap(queue.makeCommandBuffer())
        let enc2 = try XCTUnwrap(cmd2.makeComputeCommandEncoder())
        enc2.setComputePipelineState(smoothPipeline)
        enc2.setBuffer(bottomRaw, offset: 0, index: 0)
        enc2.setBuffer(bottomSmooth, offset: 0, index: 1)
        enc2.setBuffer(rawCaps, offset: 0, index: 2)
        enc2.setBuffer(smoothCaps, offset: 0, index: 3)
        enc2.setBuffer(obsBuf, offset: 0, index: 4)
        enc2.setBytes(&smoothUniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 5)
        enc2.dispatchThreads(MTLSize(width: 2 * bins, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 4, height: 1, depth: 1))
        enc2.endEncoding()
        cmd2.commit()
        cmd2.waitUntilCompleted()
        XCTAssertNil(cmd2.error)

        let rawPtr = rawCaps.contents().assumingMemoryBound(to: UInt32.self)
        let smoothPtr = smoothCaps.contents().assumingMemoryBound(to: Float.self)
        for i in 0..<bins {
            XCTAssertEqual(rawPtr[i], 0, "Fading-out window raw cap must be cleared")
            XCTAssertEqual(smoothPtr[i], 0, accuracy: 0.0001, "Fading-out window smoothed cap must be cleared")
            XCTAssertGreaterThan(rawPtr[stride + i], 70_000, "Active window raw cap must remain")
            XCTAssertGreaterThan(smoothPtr[stride + i], 0.7, "Active window smoothed cap must remain")
        }
    }

    // MARK: - Festive New Year Cursor & Cursor Snowfall

    func testFestiveCursorUniformsMatchShaderLayout() {
        // float2 x3 (24) + float x6 (24) + uint x2 (8) = 56 bytes, 8-byte alignment, matching Metal struct.
        XCTAssertEqual(MemoryLayout<FestiveCursorUniforms>.stride, 56)
        XCTAssertEqual(MemoryLayout<FestiveCursorUniforms>.offset(of: \.pointer), 8)
        XCTAssertEqual(MemoryLayout<FestiveCursorUniforms>.offset(of: \.hatSize), 16)
        XCTAssertEqual(MemoryLayout<FestiveCursorUniforms>.offset(of: \.tiltAngle), 24)
        XCTAssertEqual(MemoryLayout<FestiveCursorUniforms>.offset(of: \.speedFactor), 44)
        XCTAssertEqual(MemoryLayout<FestiveCursorUniforms>.offset(of: \.weatherMode), 48)
    }

    @MainActor
    func testFestiveCursorEmitsContinuousSnowTiltsRendersSpriteAndPersistsSetting() {
        var cursor = FestiveCursorState()
        cursor.step(cursor: SIMD2(400, 300), showHat: true, deltaTime: 1.0 / 60.0, scale: 2)
        XCTAssertTrue(cursor.isVisible)
        XCTAssertTrue(cursor.isHatVisible)

        // Resting pointer still gently showers snowflakes & sparkles.
        var idleSnow = 0
        var idleSparkles = 0
        for _ in 0..<60 {
            cursor.step(cursor: SIMD2(400, 300), showHat: true, deltaTime: 1.0 / 60.0, scale: 2)
            idleSnow += cursor.snowFlakesToEmit(deltaTime: 1.0 / 60.0, scale: 2)
            idleSparkles += cursor.festiveSparklesToEmit(deltaTime: 1.0 / 60.0, scale: 2)
        }
        XCTAssertGreaterThanOrEqual(idleSnow, 4, "Snow should gently fall from the cursor even when resting")
        XCTAssertGreaterThanOrEqual(idleSparkles, 1)

        // Moving pointer ramps up snowfall and tilts the Santa hat into motion.
        var movingSnow = 0
        var x: Float = 400
        for _ in 0..<60 {
            x += 18
            cursor.step(cursor: SIMD2(x, 300), showHat: true, deltaTime: 1.0 / 60.0, scale: 2)
            movingSnow += cursor.snowFlakesToEmit(deltaTime: 1.0 / 60.0, scale: 2)
        }
        XCTAssertGreaterThan(movingSnow, idleSnow, "Moving cursor should emit a denser snow trail")
        XCTAssertGreaterThan(cursor.tiltAngle, 0.05)
        XCTAssertLessThanOrEqual(abs(cursor.tiltAngle), FestiveCursorState.maxTiltRadians + 0.001)

        // Reduce Motion (calm) stops snow/sparkle emission and keeps hat tilt neutral.
        var calm = FestiveCursorState()
        calm.step(cursor: SIMD2(100, 100), showHat: true, deltaTime: 1.0 / 60.0, scale: 2, motionScale: 0.42)
        var calmSnow = 0
        for i in 1...30 {
            calm.step(cursor: SIMD2(100 + Float(i) * 20, 100), showHat: true, deltaTime: 1.0 / 60.0, scale: 2, motionScale: 0.42)
            calmSnow += calm.snowFlakesToEmit(deltaTime: 1.0 / 60.0, scale: 2, motionScale: 0.42)
        }
        XCTAssertEqual(calmSnow, 0)
        XCTAssertEqual(calm.tiltAngle, 0, accuracy: 0.0001)

        // Every weather mode maps to its seasonal cursor theme and renders a crisp 256x256 sprite.
        XCTAssertEqual(SeasonalCursorTheme.forMode(.snow), .santaHat)
        XCTAssertEqual(SeasonalCursorTheme.forMode(.blizzard), .santaHat)
        XCTAssertEqual(SeasonalCursorTheme.forMode(.rain), .rainUmbrella)
        XCTAssertEqual(SeasonalCursorTheme.forMode(.storm), .stormUmbrella)
        XCTAssertEqual(SeasonalCursorTheme.forMode(.sakura), .sakuraBlossom)
        XCTAssertEqual(SeasonalCursorTheme.forMode(.autumn), .autumnLeaf)
        XCTAssertEqual(SeasonalCursorTheme.forMode(.fireflies), .firefliesMoon)
        for theme in SeasonalCursorTheme.allCases {
            let img = FestiveCursorSprite.renderImage(for: theme, size: 256)
            XCTAssertNotNil(img, "Expected sprite image for \(theme)")
            XCTAssertEqual(img?.width, 256)
            XCTAssertEqual(img?.height, 256)
        }

        // Hiding only the cursor charm fades hat visibility out while keeping cursor trail active.
        var trailOnly = FestiveCursorState()
        trailOnly.step(cursor: SIMD2(300, 300), showHat: true, deltaTime: 1.0 / 60.0, scale: 2)
        XCTAssertTrue(trailOnly.isHatVisible)
        for _ in 0..<30 {
            trailOnly.step(cursor: SIMD2(300, 300), showHat: false, deltaTime: 1.0 / 60.0, scale: 2)
        }
        XCTAssertFalse(trailOnly.isHatVisible)
        XCTAssertTrue(trailOnly.isVisible)

        // AppSettings persistence for newYearCursorEnabled and cursorTrailEnabled.
        let suiteName = "com.alisnow.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults, syncLaunchAtLogin: false)
        XCTAssertTrue(settings.newYearCursorEnabled)
        XCTAssertTrue(settings.cursorTrailEnabled)
        settings.newYearCursorEnabled = false
        settings.cursorTrailEnabled = false
        let reloaded = AppSettings(defaults: defaults, syncLaunchAtLogin: false)
        XCTAssertFalse(reloaded.newYearCursorEnabled)
        XCTAssertFalse(reloaded.cursorTrailEnabled)
        settings.resetDefaults()
        XCTAssertTrue(settings.newYearCursorEnabled)
        XCTAssertTrue(settings.cursorTrailEnabled)
    }

    func testDebrisSlotsCoverOnlyLiveDebris() {
        var slots = DebrisSlots(capacity: 2048)
        XCTAssertEqual(slots.usedCount, 0)

        // A resting cursor trail must stay in a handful of slots instead of walking through the buffer.
        for frame in 0..<3000 {
            slots.advance(by: 1.0 / 30)
            if frame % 5 == 0 { _ = slots.allocate(life: 2) }
            XCTAssertLessThanOrEqual(slots.usedCount, 16)
        }
        for _ in 0..<90 { slots.advance(by: 1.0 / 30) }
        XCTAssertEqual(slots.usedCount, 0)
    }

    func testDebrisSlotsNeverReuseLiveSlotsUntilFull() {
        var slots = DebrisSlots(capacity: 4)
        XCTAssertEqual([1, 5, 1, 5].map { slots.allocate(life: $0) }, [0, 1, 2, 3])
        XCTAssertEqual(slots.allocate(life: 5), 0, "A full buffer overwrites the oldest slot")
        slots.advance(by: 1.1)
        XCTAssertEqual(slots.allocate(life: 1), 1, "Overwriting continues while every slot is inside its grace period")
        slots.advance(by: 0.1)
        XCTAssertEqual(slots.allocate(life: 1), 2, "An expired slot is reused first")
        XCTAssertEqual(slots.usedCount, 4)
        slots.removeAll()
        XCTAssertEqual(slots.usedCount, 0)
    }

    func testWeatherTransitionLeavesAndArrives() {
        var transition = WeatherTransition()
        XCTAssertEqual(transition.presence, 0)
        for _ in 0..<60 { transition.step(deltaTime: 1.0 / 30) }
        XCTAssertEqual(transition.presence, 1)
        XCTAssertFalse(transition.isRunning)

        transition.leave(over: WeatherTransition.switchSeconds)
        transition.step(deltaTime: 0.25)
        XCTAssertEqual(transition.presence, 0.5, accuracy: 0.001)
        transition.enter()
        transition.step(deltaTime: 0.1)
        XCTAssertGreaterThan(transition.presence, 0.5, "Turning back continues from the current fade")
        transition.leave(over: WeatherTransition.stopSeconds)
        for _ in 0..<60 { transition.step(deltaTime: 1.0 / 30) }
        XCTAssertEqual(transition.presence, 0)
        XCTAssertFalse(transition.isRunning)
    }

    func testReduceMotionAppliesWithoutAutoComfort() {
        let environment = ComfortEnvironment(hourOfDay: 23, displayBrightness: 0.1, reduceMotion: true, lowPowerMode: true)
        let comfort = ComfortPolicy.evaluate(
            comfortModeEnabled: false, userEyeComfort: 0, autoComfortEnabled: false, environment: environment)
        XCTAssertFalse(comfort.allowLightning)
        XCTAssertLessThanOrEqual(comfort.motionScale, 0.42)
        XCTAssertEqual(comfort.eyeComfort, 0, "Night, brightness and Low Power still belong to Auto-Comfort")
        XCTAssertTrue(comfort.activeReasons.isEmpty)
    }

    func testDisplayBrightnessIsNormalizedWhenAvailable() {
        if let level = ComfortPolicy.currentDisplayBrightness() {
            XCTAssertTrue((0...1).contains(level))
        }
    }

    func testSceneClockKeepsRunningForWeeks() {
        var clock = SceneClock(elapsed: 60 * 60 * 24 * 30)
        let start = clock.elapsed
        for _ in 0..<60 { clock.advance(by: 1.0 / 60) }
        XCTAssertEqual(clock.elapsed - start, 1, accuracy: 0.001)
        XCTAssertLessThan(clock.shaderTime, Float(SceneClock.shaderPeriod))
        let before = clock.shaderTime
        clock.advance(by: 1.0 / 60)
        XCTAssertGreaterThan(clock.shaderTime, before)
    }

    @MainActor
    func testWeatherSwitchAndPowerOffAlwaysFinish() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal device unavailable") }
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        let renderer = try SnowRenderer(mtkView: view)
        renderer.fadesOutWhenStopped = true
        // Drive frames by hand until the condition holds; each frame advances at least 1/240 s.
        func run(until done: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(6)
            while !done() && Date() < deadline {
                renderer.draw(in: view)
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return done()
        }
        func settle() {
            let end = Date().addingTimeInterval(0.4)
            _ = run { Date() >= end }
        }

        settle()
        renderer.requestWeatherMode(.sakura)
        XCTAssertEqual(renderer.weatherMode, .snow, "The old weather leaves before the new one arrives")
        XCTAssertTrue(run { renderer.weatherMode == .sakura })

        settle()
        renderer.isSnowing = false
        XCTAssertTrue(renderer.isDrawingScene, "Switching off fades instead of cutting")
        XCTAssertTrue(run { !renderer.isDrawingScene })

        // Switch weather, turn off, then return to the old weather while everything is still fading.
        renderer.isSnowing = true
        settle()
        renderer.requestWeatherMode(.autumn)
        renderer.isSnowing = false
        renderer.requestWeatherMode(.sakura)
        XCTAssertTrue(run { !renderer.isDrawingScene }, "The overlay must not keep running after it was switched off")
    }

    /// Renders real shader output off screen, attaches it to the test report and checks what must be visible.
    func testWeatherScenesRenderAndDisappearWithPresence() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let library = try shaderLibrary(on: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        for mode in [WeatherMode.snow, .storm, .sakura, .autumn, .fireflies] {
            let full = try renderScene(mode: mode, presence: 1, device: device, library: library, queue: queue)
            if mode != .fireflies {
                let covered = try renderScene(
                    mode: mode, presence: 1, coverLedge: true, device: device, library: library, queue: queue)
                XCTAssertLessThan(covered, full - 500, "\(mode) ledge shows through the window in front of it")
            }
            let half = try renderScene(mode: mode, presence: 0.5, device: device, library: library, queue: queue)
            let hidden = try renderScene(mode: mode, presence: 0, device: device, library: library, queue: queue)
            XCTAssertGreaterThan(full, 1000, "\(mode) draws nothing")
            XCTAssertLessThan(half, full, "\(mode) does not thin out")
            XCTAssertGreaterThan(half, 0)
            XCTAssertEqual(hidden, 0, "\(mode) is still visible after leaving")
        }
    }

    /// Returns the sum of alpha over the frame, in fully opaque pixels.
    private func renderScene(
        mode: WeatherMode, presence: Float, coverLedge: Bool = false, device: MTLDevice, library: MTLLibrary, queue: MTLCommandQueue
    ) throws -> Double {
        let width = 1000, height = 600, bins = 256
        func noise(_ value: Int) -> Float {
            let x = sin(Float(value) * 12.9898) * 43758.547
            return x - x.rounded(.down)
        }
        let count = mode == .fireflies ? 60 : 260
        let particles = (0..<count).map { i -> WeatherParticle in
            let depth = 0.18 + noise(i * 5 + 1) * 0.82
            return WeatherParticle(
                position: SIMD2(noise(i * 5 + 2) * Float(width), noise(i * 5 + 3) * Float(height)), velocity: SIMD2(mode == .storm ? 600 : 0, mode == .storm ? 1500 : 100),
                size: 1.6 + depth * 3.4, depth: depth, phase: noise(i * 5 + 4) * 6.28, alpha: 0.35 + depth * 0.6,
                rotation: noise(i * 5 + 5) * 6.28, spinSpeed: 0, colorVariant: noise(i * 7 + 9), splashTimer: 0
            )
        }
        let heights = (0..<bins).map { 0.45 + 0.4 * sin(Float($0) * 0.06) }
        var windows = [ObstacleRect(bounds: SIMD4(220, 200, 560, 220), kind: 0, weight: 1, zOrder: 1)]
        if coverLedge { windows.append(ObstacleRect(bounds: SIMD4(360, 120, 240, 300), kind: 0, weight: 1)) }
        let caps: [Float] = [0.7]
        var uniforms = WeatherUniforms(
            viewportSize: SIMD2(Float(width), Float(height)), mousePosition: .zero, prevMousePosition: .zero, mouseVelocity: .zero,
            deltaTime: 1.0 / 30, time: 12, windStrength: 0, cursorRadius: 0, cursorEnabled: 0, backingScale: 2,
            lightningFlash: 0, accumulationEnabled: 1, eyeComfort: 0, readingFocusStrength: 0, motionScale: 1,
            contrastSoftness: 0, santaActive: 0, santaCenterX: 0, santaDirection: 1, windowTopsEnabled: 1,
            debrisCount: 0, particleCount: UInt32(count), weatherMode: mode.shaderIndex, obstacleCount: UInt32(windows.count),
            heightmapBins: UInt32(bins), presence: presence
        )

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .managed
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        func pipeline(_ vertex: String, _ fragment: String) throws -> MTLRenderPipelineState {
            let state = MTLRenderPipelineDescriptor()
            state.vertexFunction = try XCTUnwrap(library.makeFunction(name: vertex))
            state.fragmentFunction = try XCTUnwrap(library.makeFunction(name: fragment))
            let color = try XCTUnwrap(state.colorAttachments[0])
            color.pixelFormat = .bgra8Unorm_srgb
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: state)
        }

        let particleBuffer = try XCTUnwrap(device.makeBuffer(
            bytes: particles, length: MemoryLayout<WeatherParticle>.stride * count, options: .storageModeShared))
        let uniformLength = MemoryLayout<WeatherUniforms>.stride
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(try pipeline("bottomDriftVertex", "bottomDriftFragment"))
        encoder.setVertexBytes(&uniforms, length: uniformLength, index: 0)
        encoder.setFragmentBytes(heights, length: bins * MemoryLayout<Float>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: uniformLength, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.setRenderPipelineState(try pipeline("obstacleCapVertex", "obstacleCapFragment"))
        encoder.setVertexBytes(&windows, length: MemoryLayout<ObstacleRect>.stride, index: 0)
        encoder.setVertexBytes(caps, length: MemoryLayout<Float>.stride, index: 1)
        encoder.setVertexBytes(&uniforms, length: uniformLength, index: 2)
        encoder.setFragmentBytes(&uniforms, length: uniformLength, index: 0)
        encoder.setFragmentBytes(&windows, length: MemoryLayout<ObstacleRect>.stride * windows.count, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 1)
        encoder.setRenderPipelineState(try pipeline("particleVertex", "particleFragment"))
        encoder.setVertexBuffer(particleBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: uniformLength, index: 1)
        encoder.setVertexBytes(&windows, length: MemoryLayout<ObstacleRect>.stride * windows.count, index: 2)
        encoder.setFragmentBytes(&uniforms, length: uniformLength, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
        encoder.endEncoding()
        let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
        blit.synchronize(resource: texture)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertNil(command.error)

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        var alpha = 0
        let backdrop = [40, 26, 22] // BGR night blue
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let coverage = Int(pixels[index + 3])
            alpha += coverage
            // Flatten the way the window compositor does, so the attachment shows what the user sees.
            for channel in 0..<3 {
                pixels[index + channel] = UInt8(min(255, Int(pixels[index + channel]) + backdrop[channel] * (255 - coverage) / 255))
            }
            pixels[index + 3] = 255
        }

        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider, decode: nil, shouldInterpolate: false,
            intent: .defaultIntent))
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "\(mode.rawValue)-presence-\(presence)\(coverLedge ? "-covered" : "").png"
        attachment.lifetime = .keepAlways
        add(attachment)
        return Double(alpha) / 255
    }

    func testFramePacerSlowsOnlyWhenNothingMoves() {
        var pacer = FramePacer()
        let pointer = SIMD2<Float>(10, 10)
        pacer.update(now: 0, pointer: pointer, sceneIsBusy: false)
        pacer.update(now: 2.9, pointer: pointer, sceneIsBusy: false)
        XCTAssertEqual(pacer.frameRate(target: 60, mode: .snow), 60)
        pacer.update(now: 3, pointer: pointer, sceneIsBusy: false)
        XCTAssertEqual(pacer.frameRate(target: 60, mode: .snow), 20)
        XCTAssertEqual(pacer.frameRate(target: 60, mode: .rain), 30)
        pacer.update(now: 3.1, pointer: SIMD2<Float>(11, 10), sceneIsBusy: false)
        XCTAssertEqual(pacer.frameRate(target: 60, mode: .snow), 60)
        pacer.update(now: 7, pointer: SIMD2<Float>(11, 10), sceneIsBusy: true)
        XCTAssertEqual(pacer.frameRate(target: 30, mode: .snow), 30)
    }

    @MainActor
    func testAdaptiveFrameRateSettingPersists() throws {
        let suite = "AliSnowTests.adaptive.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, syncLaunchAtLogin: false)
        XCTAssertTrue(settings.adaptiveFrameRateEnabled)
        settings.adaptiveFrameRateEnabled = false
        XCTAssertFalse(AppSettings(defaults: defaults, syncLaunchAtLogin: false).adaptiveFrameRateEnabled)
        settings.resetDefaults()
        XCTAssertTrue(settings.adaptiveFrameRateEnabled)
    }

    func testFestiveShadersCompileAndCursorSnowTrailFallsGently() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let library = try shaderLibrary(on: device)
        XCTAssertNotNil(library.makeFunction(name: "festiveCursorVertex"))
        XCTAssertNotNil(library.makeFunction(name: "festiveCursorFragment"))

        let debrisPipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "updateDebris")))
        let queue = try XCTUnwrap(device.makeCommandQueue())

        let clump = SnowDebris(
            position: SIMD2(200, 100), velocity: .zero, size: 3, life: 1.5, maxLife: 1.5,
            colorVariant: 0.5, rotation: 0, spinSpeed: 0, canRedeposit: 0, trailStyle: 0.0
        )
        let cursorFlake = SnowDebris(
            position: SIMD2(400, 100), velocity: .zero, size: 3, life: 1.5, maxLife: 1.5,
            colorVariant: 0.5, rotation: 0, spinSpeed: 0, canRedeposit: 0, trailStyle: 1.0
        )
        let raindrop = SnowDebris(
            position: SIMD2(500, 100), velocity: .zero, size: 2, life: 1.0, maxLife: 1.0,
            colorVariant: 0.5, rotation: 0, spinSpeed: 0, canRedeposit: 0, trailStyle: 3.0
        )
        let sakuraPetal = SnowDebris(
            position: SIMD2(600, 100), velocity: .zero, size: 3, life: 1.5, maxLife: 1.5,
            colorVariant: 0.5, rotation: 0, spinSpeed: 0, canRedeposit: 0, trailStyle: 4.0
        )
        let items = [clump, cursorFlake, raindrop, sakuraPetal]
        let debrisBuf = try XCTUnwrap(device.makeBuffer(
            bytes: items,
            length: MemoryLayout<SnowDebris>.stride * items.count,
            options: .storageModeShared
        ))
        let dummyObs = try XCTUnwrap(device.makeBuffer(length: MemoryLayout<ObstacleRect>.stride, options: .storageModeShared))
        let dummyFloor = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
        let dummyCap = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
        let dummySmooth = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))

        var uniforms = WeatherUniforms(
            viewportSize: .init(800, 600), mousePosition: .zero, prevMousePosition: .zero, mouseVelocity: .zero,
            deltaTime: 1.0 / 30, time: 1, windStrength: 0, cursorRadius: 18, cursorEnabled: 0, backingScale: 1,
            lightningFlash: 0, accumulationEnabled: 0, eyeComfort: 0, readingFocusStrength: 0, motionScale: 1,
            contrastSoftness: 0, santaActive: 0, santaCenterX: 0, santaDirection: 1, windowTopsEnabled: 0,
            debrisCount: UInt32(items.count), particleCount: 0, weatherMode: 0, obstacleCount: 0, heightmapBins: 1
        )
        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        let enc = try XCTUnwrap(cmd.makeComputeCommandEncoder())
        enc.setComputePipelineState(debrisPipeline)
        enc.setBuffer(debrisBuf, offset: 0, index: 0)
        enc.setBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
        enc.setBuffer(dummyObs, offset: 0, index: 2)
        enc.setBuffer(dummyFloor, offset: 0, index: 3)
        enc.setBuffer(dummyCap, offset: 0, index: 4)
        enc.setBuffer(dummySmooth, offset: 0, index: 5)
        enc.dispatchThreads(MTLSize(width: items.count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: items.count, height: 1, depth: 1))
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        XCTAssertNil(cmd.error)

        let out = debrisBuf.contents().assumingMemoryBound(to: SnowDebris.self)
        XCTAssertGreaterThan(out[0].velocity.y, out[1].velocity.y * 4.0, "Cursor snow trail should float gently compared to heavy clumps")
        XCTAssertGreaterThan(out[2].velocity.y, out[1].velocity.y * 2.0, "Umbrella raindrops should fall faster than snowflakes")
        XCTAssertLessThan(out[3].velocity.y, out[1].velocity.y, "Sakura petals should flutter more gently than snow")
        XCTAssertGreaterThan(out[1].velocity.y, 0, "Cursor snow trail should still drift downward")
    }

    func testSnowfallStaysUniformBelowWindowLedges() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let library = try shaderLibrary(on: device)
        let updatePipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "updateWeather")))
        let queue = try XCTUnwrap(device.makeCommandQueue())

        // 5 foreground flakes crossing a window top edge: only id % 5 == 0 lands; the rest continue falling evenly below.
        let particles = (0..<5).map { idx in
            WeatherParticle(
                position: SIMD2<Float>(Float(150 + idx * 80), 99), velocity: SIMD2<Float>(0, 120),
                size: 3, depth: 0.9, phase: 0, alpha: 1, rotation: 0, spinSpeed: 0,
                colorVariant: 0.2, splashTimer: 0
            )
        }
        var uniforms = WeatherUniforms(
            viewportSize: .init(800, 600), mousePosition: .zero, prevMousePosition: .zero, mouseVelocity: .zero,
            deltaTime: 1.0 / 30, time: 1, windStrength: 0, cursorRadius: 0, cursorEnabled: 0, backingScale: 1,
            lightningFlash: 0, accumulationEnabled: 1, eyeComfort: 0, readingFocusStrength: 1, motionScale: 1,
            contrastSoftness: 0, santaActive: 0, santaCenterX: 0, santaDirection: 1, windowTopsEnabled: 1,
            debrisCount: 0, particleCount: 5, weatherMode: 0, obstacleCount: 1, heightmapBins: 1
        )
        var window = ObstacleRect(bounds: SIMD4<Float>(0, 100, 800, 400), kind: 0, weight: 1.0)
        let particleBuf = try XCTUnwrap(device.makeBuffer(
            bytes: particles,
            length: MemoryLayout<WeatherParticle>.stride * particles.count,
            options: .storageModeShared
        ))
        let floorBuf = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
        let capBuf = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
        let smoothBuf = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
        memset(floorBuf.contents(), 0, 4)
        memset(capBuf.contents(), 0, 4)
        memset(smoothBuf.contents(), 0, 4)

        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        let enc = try XCTUnwrap(cmd.makeComputeCommandEncoder())
        enc.setComputePipelineState(updatePipeline)
        enc.setBuffer(particleBuf, offset: 0, index: 0)
        enc.setBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
        enc.setBytes(&window, length: MemoryLayout<ObstacleRect>.stride, index: 2)
        enc.setBuffer(floorBuf, offset: 0, index: 3)
        enc.setBuffer(capBuf, offset: 0, index: 4)
        enc.setBuffer(smoothBuf, offset: 0, index: 5)
        enc.dispatchThreads(MTLSize(width: 5, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 5, height: 1, depth: 1))
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        XCTAssertNil(cmd.error)

        let out = particleBuf.contents().assumingMemoryBound(to: WeatherParticle.self)
        XCTAssertGreaterThan(capBuf.contents().load(as: UInt32.self), 0, "Window cap should still accumulate snow")
        XCTAssertLessThan(out[0].position.y, 0, "Landed flake respawns above the viewport")
        for idx in 1..<5 {
            XCTAssertGreaterThan(out[idx].position.y, 100, "Remaining 80% of foreground flakes continue past window top edge")
        }
    }

    @MainActor
    func testTurningOffKeepsObstaclesDuringFadeOutUntilPaused() throws {
        XCTAssertFalse(OverlayActivityPolicy.shouldClearObstaclesNow(backgroundAllowed: true, rendererIsDrawingScene: true))
        XCTAssertFalse(OverlayActivityPolicy.shouldClearObstaclesNow(backgroundAllowed: true, rendererIsDrawingScene: false))
        XCTAssertFalse(OverlayActivityPolicy.shouldClearObstaclesNow(backgroundAllowed: false, rendererIsDrawingScene: true))
        XCTAssertTrue(OverlayActivityPolicy.shouldClearObstaclesNow(backgroundAllowed: false, rendererIsDrawingScene: false))

        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal device unavailable") }
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        let renderer = try SnowRenderer(mtkView: view)
        renderer.fadesOutWhenStopped = true
        renderer.updateObstacles([
            TrackedObstacle(id: 1, rect: ObstacleRect(bounds: SIMD4<Float>(20, 40, 260, 140), kind: 0, weight: 1))
        ])

        let settleDeadline = Date().addingTimeInterval(0.35)
        while Date() < settleDeadline {
            renderer.draw(in: view)
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        renderer.isSnowing = false
        XCTAssertTrue(renderer.isDrawingScene, "Turning off smoothly fades instead of cutting immediately")
        XCTAssertFalse(OverlayActivityPolicy.shouldClearObstaclesNow(
            backgroundAllowed: false, rendererIsDrawingScene: renderer.isDrawingScene
        ), "Obstacles must stay active during fade-out so Reading Focus does not flash brighter")

        let fadeDeadline = Date().addingTimeInterval(4)
        while renderer.isDrawingScene && Date() < fadeDeadline {
            renderer.draw(in: view)
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(renderer.isDrawingScene)
        XCTAssertTrue(OverlayActivityPolicy.shouldClearObstaclesNow(
            backgroundAllowed: false, rendererIsDrawingScene: renderer.isDrawingScene
        ))
    }

    func testNativeFullscreenBackdropDetectsNotchedFullscreenSpaces() {
        let notchedScreen = CGRect(x: 0, y: 0, width: 1710, height: 1112)
        let secondaryScreen = CGRect(x: 1710, y: 0, width: 1920, height: 1080)
        // Native fullscreen QuickTime on a notched MacBook sits below the 38pt camera housing.
        let notchedQuickTime = VisibleWindowInfo(
            windowID: 554,
            rect: CGRect(x: 0, y: 38, width: 1710, height: 1074),
            ownerName: "QuickTime Player"
        )
        let splitViewLeft = VisibleWindowInfo(
            windowID: 555,
            rect: CGRect(x: 0, y: 38, width: 850, height: 1074),
            ownerName: "Safari"
        )
        let classicFullscreen = VisibleWindowInfo(
            windowID: 556,
            rect: CGRect(x: 0, y: 0, width: 1710, height: 1112),
            ownerName: "VLC"
        )
        let smallRegularWindow = VisibleWindowInfo(
            windowID: 557,
            rect: CGRect(x: 200, y: 180, width: 700, height: 500),
            ownerName: "Notes"
        )
        let secondaryDesktopWindow = VisibleWindowInfo(
            windowID: 558,
            rect: CGRect(x: 1800, y: 120, width: 1200, height: 800),
            ownerName: "Safari"
        )
        let backdrop = CGRect(x: 0, y: 0, width: 1710, height: 1112)

        XCTAssertTrue(DesktopObstacleScanner.isScreenCoveredByFullscreenWindow(
            windows: [notchedQuickTime],
            screenQuartzRect: notchedScreen,
            fullscreenBackdrops: [backdrop]
        ))
        XCTAssertTrue(DesktopObstacleScanner.isScreenCoveredByFullscreenWindow(
            windows: [splitViewLeft],
            screenQuartzRect: notchedScreen,
            fullscreenBackdrops: [backdrop]
        ), "Split View native fullscreen on a notched display must also pause weather")
        XCTAssertTrue(DesktopObstacleScanner.isScreenCoveredByFullscreenWindow(
            windows: [classicFullscreen],
            screenQuartzRect: notchedScreen,
            fullscreenBackdrops: []
        ), "Legacy fullscreen check must continue working on older macOS without WindowManager backdrop")
        XCTAssertFalse(DesktopObstacleScanner.isScreenCoveredByFullscreenWindow(
            windows: [notchedQuickTime, secondaryDesktopWindow],
            screenQuartzRect: secondaryScreen,
            fullscreenBackdrops: [backdrop]
        ), "Primary display's Fullscreen Backdrop must not suppress a secondary display")
        XCTAssertFalse(DesktopObstacleScanner.isScreenCoveredByFullscreenWindow(
            windows: [],
            screenQuartzRect: notchedScreen,
            fullscreenBackdrops: [backdrop]
        ), "A backdrop without any fullscreen-height app window (e.g. desktop/Show Desktop) must not hide weather")
        XCTAssertFalse(DesktopObstacleScanner.isScreenCoveredByFullscreenWindow(
            windows: [smallRegularWindow],
            screenQuartzRect: notchedScreen,
            fullscreenBackdrops: [backdrop]
        ), "Shrunken Mission Control or regular floating windows must not be treated as fullscreen")
        XCTAssertFalse(DesktopObstacleScanner.isScreenCoveredByFullscreenWindow(
            windows: [notchedQuickTime],
            screenQuartzRect: notchedScreen,
            fullscreenBackdrops: [CGRect(x: 1851, y: 0, width: 1710, height: 1112)]
        ), "Off-screen Fullscreen Backdrop during Space swipe must not trigger fullscreen")
        XCTAssertFalse(DesktopObstacleScanner.isScreenCoveredByFullscreenWindow(
            windows: [notchedQuickTime],
            screenQuartzRect: notchedScreen,
            fullscreenBackdrops: []
        ), "Regular maximized window below menu bar without Fullscreen Backdrop is not fullscreen")
    }

    func testLowerForegroundWindowAccumulatesSnowBeneathMaximizedBackgroundWindow() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let library = try shaderLibrary(on: device)
        let updatePipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "updateWeather")))
        let queue = try XCTUnwrap(device.makeCommandQueue())

        let count = 40
        let particles = (0..<count).map { idx in
            WeatherParticle(
                position: SIMD2<Float>(120 + Float(idx) * 10, 35),
                velocity: SIMD2<Float>(0, 120),
                size: 3, depth: 0.9, phase: 0, alpha: 1, rotation: 0, spinSpeed: 0,
                colorVariant: 0.2, splashTimer: 0
            )
        }
        let obstacles = [
            // Slot 0: maximized background window at y=40 (behind foreground window)
            ObstacleRect(bounds: SIMD4<Float>(0, 40, 800, 560), kind: 0, weight: 1, capBins: 1, zOrder: 1),
            // Slot 1: lower foreground window at y=100 (in front of background window)
            ObstacleRect(bounds: SIMD4<Float>(80, 100, 520, 320), kind: 0, weight: 1, capBins: 1, zOrder: 0)
        ]
        var uniforms = WeatherUniforms(
            viewportSize: .init(800, 600), mousePosition: .zero, prevMousePosition: .zero, mouseVelocity: .zero,
            deltaTime: 1.0 / 30, time: 1, windStrength: 0, cursorRadius: 0, cursorEnabled: 0, backingScale: 1,
            lightningFlash: 0, accumulationEnabled: 1, eyeComfort: 0, readingFocusStrength: 1, motionScale: 1,
            contrastSoftness: 0, santaActive: 0, santaCenterX: 0, santaDirection: 1, windowTopsEnabled: 1,
            debrisCount: 0, particleCount: UInt32(count), weatherMode: 0, obstacleCount: 2, heightmapBins: 1,
            capStride: 1, capWorkWidth: 1
        )
        let particleBuf = try XCTUnwrap(device.makeBuffer(
            bytes: particles,
            length: MemoryLayout<WeatherParticle>.stride * count,
            options: .storageModeShared
        ))
        let obsBuf = try XCTUnwrap(device.makeBuffer(
            bytes: obstacles,
            length: MemoryLayout<ObstacleRect>.stride * obstacles.count,
            options: .storageModeShared
        ))
        let floorBuf = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
        let capBuf = try XCTUnwrap(device.makeBuffer(length: 8, options: .storageModeShared))
        let smoothBuf = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
        memset(floorBuf.contents(), 0, 4)
        memset(capBuf.contents(), 0, 8)
        memset(smoothBuf.contents(), 0, 4)

        // Step 30 frames so flakes fall from y=35 across both y=40 and y=100.
        for step in 0..<30 {
            uniforms.time = 1 + Float(step) / 30
            let cmd = try XCTUnwrap(queue.makeCommandBuffer())
            let enc = try XCTUnwrap(cmd.makeComputeCommandEncoder())
            enc.setComputePipelineState(updatePipeline)
            enc.setBuffer(particleBuf, offset: 0, index: 0)
            enc.setBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
            enc.setBuffer(obsBuf, offset: 0, index: 2)
            enc.setBuffer(floorBuf, offset: 0, index: 3)
            enc.setBuffer(capBuf, offset: 0, index: 4)
            enc.setBuffer(smoothBuf, offset: 0, index: 5)
            enc.dispatchThreads(MTLSize(width: count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: count, height: 1, depth: 1))
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            XCTAssertNil(cmd.error)
        }

        let caps = capBuf.contents().assumingMemoryBound(to: UInt32.self)
        XCTAssertGreaterThan(caps[0], 0, "Upper background window should still accumulate snow")
        XCTAssertGreaterThan(caps[1], 0, "Lower foreground window must not be starved by an upper background window")
    }

    func testWeatherStillFallsBeneathStackOfWindows() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let library = try shaderLibrary(on: device)
        let pipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "updateWeather")))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let count = 1000, ledges = 6

        for (mode, minimumShare) in [(WeatherMode.snow, 0.55), (.rain, 0.20), (.storm, 0.20)] {
            let particles = (0..<count).map { index in
                WeatherParticle(
                    position: SIMD2<Float>(300 + Float(index) * 0.4, 30), velocity: SIMD2<Float>(0, 600),
                    size: 3, depth: 0.9, phase: 0, alpha: 1, rotation: 0, spinSpeed: 0, colorVariant: 0.2, splashTimer: 0)
            }
            // Cascaded windows, each lower one in front, so every top edge is visible.
            let obstacles = (0..<ledges).map { index in
                ObstacleRect(
                    bounds: SIMD4<Float>(0, 40 + Float(index) * 15, 1000, 900), kind: 0, weight: 1, capBins: 1,
                    zOrder: Float(ledges - index))
            }
            var uniforms = WeatherUniforms(
                viewportSize: .init(1000, 2000), mousePosition: .zero, prevMousePosition: .zero, mouseVelocity: .zero,
                deltaTime: 1.0 / 60, time: 1, windStrength: 0, cursorRadius: 0, cursorEnabled: 0, backingScale: 1,
                lightningFlash: 0, accumulationEnabled: 1, eyeComfort: 0, readingFocusStrength: 0, motionScale: 1,
                contrastSoftness: 0, santaActive: 0, santaCenterX: 0, santaDirection: 1, windowTopsEnabled: 1,
                debrisCount: 0, particleCount: UInt32(count), weatherMode: mode.shaderIndex, obstacleCount: UInt32(ledges),
                heightmapBins: 1, capStride: 1, capWorkWidth: 1)
            let particleBuffer = try XCTUnwrap(device.makeBuffer(
                bytes: particles, length: MemoryLayout<WeatherParticle>.stride * count, options: .storageModeShared))
            let zeros = [UInt32](repeating: 0, count: ledges)
            func zeroBuffer() throws -> MTLBuffer {
                try XCTUnwrap(device.makeBuffer(bytes: zeros, length: ledges * 4, options: .storageModeShared))
            }
            let floor = try zeroBuffer(), caps = try zeroBuffer(), smoothed = try zeroBuffer()

            for _ in 0..<16 {
                let command = try XCTUnwrap(queue.makeCommandBuffer())
                let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
                encoder.setComputePipelineState(pipeline)
                encoder.setBuffer(particleBuffer, offset: 0, index: 0)
                encoder.setBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
                encoder.setBytes(obstacles, length: MemoryLayout<ObstacleRect>.stride * ledges, index: 2)
                encoder.setBuffer(floor, offset: 0, index: 3)
                encoder.setBuffer(caps, offset: 0, index: 4)
                encoder.setBuffer(smoothed, offset: 0, index: 5)
                encoder.dispatchThreads(
                    MTLSize(width: count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 20, height: 1, depth: 1))
                encoder.endEncoding()
                command.commit()
                command.waitUntilCompleted()
                XCTAssertNil(command.error)
            }

            let result = particleBuffer.contents().assumingMemoryBound(to: WeatherParticle.self)
            let passed = (0..<count).filter { result[$0].position.y > 125 }.count
            XCTAssertGreaterThan(Double(passed) / Double(count), minimumShare, "\(mode) runs dry beneath stacked windows")
            let depths = caps.contents().assumingMemoryBound(to: UInt32.self)
            XCTAssertGreaterThan(depths[0], 0)
            XCTAssertGreaterThan(depths[1], 0, "\(mode) starves the second ledge")
        }
    }

    func testFirefliesStayVisibleUnderDefaultReadingFocus() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let library = try shaderLibrary(on: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())

        func peakChannel(readingFocus: Float, eyeComfort: Float, contrastSoftness: Float) throws -> Int {
            let size = 128
            // Choose phase/time where fireflyGlow == 1.0 (peak of blink).
            let firefly = WeatherParticle(
                position: SIMD2<Float>(64, 64), velocity: .zero, size: 5, depth: 1,
                phase: 0.2 * 2 * .pi, alpha: 1, rotation: 0, spinSpeed: 0,
                colorVariant: 0.2, splashTimer: 0
            )
            var window = ObstacleRect(bounds: SIMD4<Float>(0, 0, Float(size), Float(size)), kind: 0, weight: 1)
            var uniforms = WeatherUniforms(
                viewportSize: SIMD2<Float>(Float(size), Float(size)),
                mousePosition: .zero, prevMousePosition: .zero, mouseVelocity: .zero,
                deltaTime: 1.0 / 30, time: 0, windStrength: 0, cursorRadius: 0, cursorEnabled: 0, backingScale: 2,
                lightningFlash: 0, accumulationEnabled: 0, eyeComfort: eyeComfort,
                readingFocusStrength: readingFocus, motionScale: 1, contrastSoftness: contrastSoftness,
                santaActive: 0, santaCenterX: 0, santaDirection: 1, windowTopsEnabled: 1,
                debrisCount: 0, particleCount: 1, weatherMode: WeatherMode.fireflies.shaderIndex,
                obstacleCount: 1, heightmapBins: 1, presence: 1
            )

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm_srgb, width: size, height: size, mipmapped: false
            )
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .managed
            let tex = try XCTUnwrap(device.makeTexture(descriptor: desc))
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = tex
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

            let pipeDesc = MTLRenderPipelineDescriptor()
            pipeDesc.vertexFunction = try XCTUnwrap(library.makeFunction(name: "particleVertex"))
            pipeDesc.fragmentFunction = try XCTUnwrap(library.makeFunction(name: "particleFragment"))
            let color = try XCTUnwrap(pipeDesc.colorAttachments[0])
            color.pixelFormat = .bgra8Unorm_srgb
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            let pipeline = try device.makeRenderPipelineState(descriptor: pipeDesc)

            let pBuf = try XCTUnwrap(device.makeBuffer(
                bytes: [firefly], length: MemoryLayout<WeatherParticle>.stride, options: .storageModeShared
            ))
            let cmd = try XCTUnwrap(queue.makeCommandBuffer())
            let enc = try XCTUnwrap(cmd.makeRenderCommandEncoder(descriptor: pass))
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBuffer(pBuf, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
            enc.setVertexBytes(&window, length: MemoryLayout<ObstacleRect>.stride, index: 2)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            enc.endEncoding()
            let blit = try XCTUnwrap(cmd.makeBlitCommandEncoder())
            blit.synchronize(resource: tex)
            blit.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            XCTAssertNil(cmd.error)

            var pixels = [UInt8](repeating: 0, count: size * size * 4)
            tex.getBytes(&pixels, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
            var peak = 0
            for i in stride(from: 0, to: pixels.count, by: 4) {
                peak = max(peak, Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
            }
            return peak
        }

        let unDimmed = try peakChannel(readingFocus: 0, eyeComfort: 0.35, contrastSoftness: 0.1575)
        let overWindow = try peakChannel(readingFocus: 1, eyeComfort: 0.35, contrastSoftness: 0.1575)
        XCTAssertLessThan(overWindow, unDimmed, "Reading Focus should still softly dim fireflies over open windows")
        XCTAssertGreaterThan(overWindow, 100, "Fireflies must not collapse to near-black under default Reading Focus")
    }
}
