import Metal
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

    // MARK: - Cursor Snowball

    func testSnowballUniformsMatchShaderLayout() {
        // float4 x3 (48) + float2 x3 (24) + float x6 (24) = 96 bytes, already a multiple of
        // the 16-byte alignment, exactly like the Metal struct.
        XCTAssertEqual(MemoryLayout<SnowballUniforms>.stride, 96)
        XCTAssertEqual(MemoryLayout<SnowballUniforms>.offset(of: \.viewportSize), 48)
        XCTAssertEqual(MemoryLayout<SnowballUniforms>.offset(of: \.radius), 72)
        XCTAssertEqual(MemoryLayout<SnowballUniforms>.offset(of: \.seed), 92)
    }

    func testSnowballAppearsNextToPointerAndChasesIt() {
        var ball = CursorSnowballState()
        let scale: Float = 2
        let offset = CursorSnowballState.restOffsetPoints * scale
        XCTAssertFalse(ball.isVisible)

        ball.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: scale)
        XCTAssertTrue(ball.isVisible)
        XCTAssertEqual(ball.position.x, 100 + offset.x, accuracy: 0.5)
        XCTAssertEqual(ball.position.y, 100 + offset.y, accuracy: 0.5)

        // Pointer jumps right: the ball runs after it, rolls forward, and settles at the offset.
        let cursor = SIMD2<Float>(700, 100)
        var maxSpeed: Float = 0
        for _ in 0..<180 {
            ball.step(cursor: cursor, deltaTime: 1.0 / 60.0, scale: scale)
            maxSpeed = max(maxSpeed, simd_length(ball.velocity))
        }
        XCTAssertLessThanOrEqual(maxSpeed, CursorSnowballState.maxSpeedPoints * scale + 0.01)
        XCTAssertEqual(ball.position.x, cursor.x + offset.x, accuracy: 1)
        XCTAssertEqual(ball.position.y, cursor.y + offset.y, accuracy: 1)
        XCTAssertLessThan(simd_length(ball.velocity), 5)
        XCTAssertEqual(ball.visibility, 1, accuracy: 0.0001)
    }

    func testSnowballRollsInTravelDirection() {
        // The point of the ball facing the viewer must travel the same way as the ball.
        // Short moves keep the total roll under a quarter turn so the direction is unambiguous.
        let front = SIMD3<Float>(0, 0, 1)

        var right = CursorSnowballState()
        right.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: 1)
        for _ in 0..<4 { right.step(cursor: SIMD2(130, 100), deltaTime: 1.0 / 60.0, scale: 1) }
        let movedRight = right.orientation.act(front)
        XCTAssertGreaterThan(movedRight.x, 0.05)
        XCTAssertEqual(movedRight.y, 0, accuracy: 0.001)
        XCTAssertGreaterThan(right.squash(scale: 1), 0)

        var down = CursorSnowballState()
        down.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: 1)
        for _ in 0..<4 { down.step(cursor: SIMD2(100, 130), deltaTime: 1.0 / 60.0, scale: 1) }
        let movedDown = down.orientation.act(front)
        XCTAssertGreaterThan(movedDown.y, 0.05)
        XCTAssertEqual(movedDown.x, 0, accuracy: 0.001)

        // Rotation stays a pure rotation after a long run.
        for i in 0..<2000 {
            right.step(cursor: SIMD2(Float(i % 2) * 900, 300), deltaTime: 1.0 / 60.0, scale: 2)
        }
        XCTAssertEqual(simd_length(right.orientation.vector), 1, accuracy: 0.0001)
        let m = right.uniforms(viewportSize: SIMD2(1000, 800), scale: 2, contrastSoftness: 0, time: 0)
        XCTAssertEqual(simd_length(SIMD3(m.bodyFromView0.x, m.bodyFromView0.y, m.bodyFromView0.z)), 1, accuracy: 0.001)
    }

    func testSnowballShedsCrumbsOnlyWhileRunning() {
        var ball = CursorSnowballState()
        ball.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: 2)
        XCTAssertEqual(ball.crumbsToShed(deltaTime: 1.0 / 60.0, scale: 2), 0, "Resting ball sheds nothing")

        var crumbs = 0
        for _ in 0..<20 {
            ball.step(cursor: SIMD2(1500, 100), deltaTime: 1.0 / 60.0, scale: 2)
            crumbs += ball.crumbsToShed(deltaTime: 1.0 / 60.0, scale: 2)
        }
        XCTAssertGreaterThan(crumbs, 3)
        XCTAssertLessThanOrEqual(crumbs, 20 * 6)
        // Crumbs break off behind the ball (it runs right, so to its left).
        XCTAssertLessThan(ball.crumbOrigin(scale: 2).x, ball.position.x)

        var calm = CursorSnowballState()
        calm.step(cursor: SIMD2(100, 100), deltaTime: 1.0 / 60.0, scale: 2, motionScale: 0.5)
        var calmCrumbs = 0
        for _ in 0..<20 {
            calm.step(cursor: SIMD2(1500, 100), deltaTime: 1.0 / 60.0, scale: 2, motionScale: 0.5)
            calmCrumbs += calm.crumbsToShed(deltaTime: 1.0 / 60.0, scale: 2, motionScale: 0.5)
        }
        XCTAssertEqual(calmCrumbs, 0, "Calm motion keeps the screen still")
    }

    func testSnowballCalmMotionDoesNotOvershoot() {
        var ball = CursorSnowballState()
        ball.step(cursor: SIMD2(0, 0), deltaTime: 1.0 / 60.0, scale: 1, motionScale: 0.5)
        let targetX = 500 + CursorSnowballState.restOffsetPoints.x
        var furthest: Float = 0
        for _ in 0..<240 {
            ball.step(cursor: SIMD2(500, 0), deltaTime: 1.0 / 60.0, scale: 1, motionScale: 0.5)
            furthest = max(furthest, ball.position.x)
        }
        XCTAssertLessThanOrEqual(furthest, targetX + 0.5)
    }

    func testSnowballFadesWhenPointerLeavesDisplayAndReappearsAtPointer() {
        var ball = CursorSnowballState()
        ball.step(cursor: SIMD2(50, 50), deltaTime: 1.0 / 60.0, scale: 1)
        for _ in 0..<30 { ball.step(cursor: SIMD2(50, 50), deltaTime: 1.0 / 60.0, scale: 1) }
        for _ in 0..<30 { ball.step(cursor: nil, deltaTime: 1.0 / 60.0, scale: 1) }
        XCTAssertFalse(ball.isVisible)

        ball.step(cursor: SIMD2(900, 600), deltaTime: 1.0 / 60.0, scale: 1)
        XCTAssertTrue(ball.isVisible)
        XCTAssertEqual(ball.position.x, 900 + CursorSnowballState.restOffsetPoints.x, accuracy: 0.5)
    }

    func testSnowballHandlesZeroAndHugeFrameTimes() {
        var ball = CursorSnowballState()
        ball.step(cursor: SIMD2(10, 10), deltaTime: 0, scale: 2)
        XCTAssertFalse(ball.isVisible)
        ball.step(cursor: SIMD2(10, 10), deltaTime: 1.0 / 60.0, scale: 2)
        ball.step(cursor: SIMD2(3000, 2000), deltaTime: 5, scale: 2)
        XCTAssertTrue(ball.position.x.isFinite && ball.position.y.isFinite)
        XCTAssertTrue(ball.orientation.vector.x.isFinite && ball.orientation.vector.w.isFinite)
    }

    @MainActor
    func testSnowballSettingDefaultsOnAndPersists() {
        let suiteName = "com.alisnow.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults, syncLaunchAtLogin: false)
        XCTAssertTrue(settings.cursorSnowballEnabled)
        settings.cursorSnowballEnabled = false
        XCTAssertFalse(AppSettings(defaults: defaults, syncLaunchAtLogin: false).cursorSnowballEnabled)
        settings.resetDefaults()
        XCTAssertTrue(settings.cursorSnowballEnabled)
    }
}
