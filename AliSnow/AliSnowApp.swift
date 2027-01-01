import AppKit
import Combine
import MetalKit
import SwiftUI

@MainActor
final class SnowOverlayManager: ObservableObject {
    private struct DisplayOverlay {
        let displayID: CGDirectDisplayID
        let window: NSWindow
        let mtkView: MTKView
        let renderer: SnowRenderer
    }

    private struct ScanConfigSnapshot: Equatable {
        let isActive: Bool
        let weatherMode: WeatherMode
        let accumulationEnabled: Bool
        let desktopFoldersEnabled: Bool
        let windowTopsEnabled: Bool
        let readingFocusEnabled: Bool
    }

    @Published private(set) var trackedObstacleCount: Int = 0
    @Published private(set) var activeParticleCount: Int = 0
    @Published private(set) var effectiveFPS: Int = AppSettings.defaultTargetFPS
    @Published private(set) var activeComfortReasons: [String] = []
    @Published private(set) var effectiveEyeComfort: Double = 0.35
    @Published private(set) var rendererErrorMessage: String?
    @Published private(set) var shaderSourceLabel: String = "Metal"

    private let settings: AppSettings
    private let scanQueue = DispatchQueue(label: "com.alisnow.obstacle-scanner", qos: .utility)
    private var overlaysByDisplay: [CGDirectDisplayID: DisplayOverlay] = [:]
    private var cancellables: Set<AnyCancellable> = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var idleObstacleTimer: Timer?
    private var comfortTimer: Timer?
    private var fullscreenCheckTimer: Timer?
    private var isScanInFlight = false
    private var scanRequestedWhileBusy = false
    private var dragInProgress = false
    private var lastDragDispatchTime: CFTimeInterval = 0
    private var clickScanScheduled = false
    /// Windows vanish from the list when the Space changes. That is not a closed window, so no avalanche.
    private var avalanchesMutedUntil: TimeInterval = -.infinity
    private var cachedFinderIcons: [DesktopIcon] = []
    private var lastFinderScanDate: Date = .distantPast
    private var dockApp: NSRunningApplication?
    private var cachedAXDockPanel: CGRect?
    private var lastDockCheck = -Double.infinity
    private var dragEventMonitor: Any?
    private var lastScanConfig: ScanConfigSnapshot?
    /// Comfort inputs (hour, IOKit brightness, Reduce Motion, Low Power) are cached so that
    /// slider drags and other settings changes never hit IOKit. Refreshed by the comfort timer,
    /// by system notifications, or when the cache is older than `comfortEnvironmentMaxAge`.
    private static let comfortEnvironmentMaxAge: TimeInterval = 30
    private var cachedComfortEnvironment: ComfortEnvironment?
    private var cachedComfortIncludesBrightness = false
    private var lastComfortEnvironmentRefresh: TimeInterval = -.infinity

    private var isScreenLocked = false
    private var isDisplayAsleep = false
    private var isSessionInactive = false
    private var fullscreenDisplays: Set<CGDirectDisplayID> = []
    private var occludedDisplays: Set<CGDirectDisplayID> = []

    init(settings: AppSettings) {
        self.settings = settings
        self.lastScanConfig = currentScanConfig()
        setupOverlays()
        bindSettingsAndSystemEvents()
        triggerObstacleScanNow()
    }

    func clearAccumulation() {
        for overlay in overlaysByDisplay.values {
            overlay.renderer.clearAccumulation(animated: true)
        }
    }

    func summonSanta() {
        guard settings.weatherMode.supportsSantaPlow else { return }
        if !settings.isActive {
            settings.isActive = true
        }
        for overlay in overlaysByDisplay.values {
            overlay.renderer.summonSanta()
        }
    }

    private func currentScanConfig() -> ScanConfigSnapshot {
        ScanConfigSnapshot(
            isActive: settings.isActive,
            weatherMode: settings.weatherMode,
            accumulationEnabled: settings.accumulationEnabled,
            desktopFoldersEnabled: settings.desktopFoldersEnabled,
            windowTopsEnabled: settings.windowTopsEnabled,
            readingFocusEnabled: settings.readingFocusEnabled
        )
    }

    private var needsObstacleScan: Bool {
        let needsAccumulationScan = settings.accumulationEnabled
            && settings.weatherMode.supportsAccumulation
        return needsAccumulationScan || settings.readingFocusEnabled
    }

    private func activityInputs(for displayID: CGDirectDisplayID) -> OverlayActivityInputs {
        OverlayActivityInputs(
            userActive: settings.isActive,
            screenLocked: isScreenLocked,
            displayAsleep: isDisplayAsleep,
            sessionInactive: isSessionInactive,
            fullscreenAppCovering: fullscreenDisplays.contains(displayID),
            overlayOccluded: occludedDisplays.contains(displayID)
        )
    }

    private func shouldOrderOutWindow(for displayID: CGDirectDisplayID) -> Bool {
        !settings.isActive
            || isScreenLocked
            || isDisplayAsleep
            || isSessionInactive
            || fullscreenDisplays.contains(displayID)
    }

    private var globalActivityInputs: OverlayActivityInputs {
        OverlayActivityInputs(
            userActive: settings.isActive,
            screenLocked: isScreenLocked,
            displayAsleep: isDisplayAsleep,
            sessionInactive: isSessionInactive
        )
    }

    private var hasAnyRenderingDisplay: Bool {
        overlaysByDisplay.keys.contains { displayID in
            OverlayActivityPolicy.shouldRender(activityInputs(for: displayID))
        }
    }

    private func bindSettingsAndSystemEvents() {
        settings.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let nextConfig = self.currentScanConfig()
                    let scanConfigChanged = (nextConfig != self.lastScanConfig)
                    self.lastScanConfig = nextConfig
                    self.applySettings()
                    if scanConfigChanged {
                        self.triggerObstacleScanNow()
                    }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.setupOverlays()
                self?.triggerObstacleScanNow()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applySettings(refreshEnvironment: true)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self, let window = notification.object as? NSWindow else { return }
                self.handleOcclusionChange(for: window)
            }
            .store(in: &cancellables)

        let workspaceNC = NSWorkspace.shared.notificationCenter
        workspaceNC.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applySettings(refreshEnvironment: true)
            }
            .store(in: &cancellables)

        // Suspend all rendering and timers while displays sleep, system sleeps, or user switches session
        workspaceNC.publisher(for: NSWorkspace.screensDidSleepNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isDisplayAsleep = true
                self?.applySettings()
            }
            .store(in: &cancellables)

        workspaceNC.publisher(for: NSWorkspace.screensDidWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isDisplayAsleep = false
                self?.applySettings(refreshEnvironment: true)
                self?.triggerObstacleScanNow()
            }
            .store(in: &cancellables)

        workspaceNC.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isDisplayAsleep = true
                self?.applySettings()
            }
            .store(in: &cancellables)

        workspaceNC.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isDisplayAsleep = false
                self?.applySettings(refreshEnvironment: true)
                self?.triggerObstacleScanNow()
            }
            .store(in: &cancellables)

        workspaceNC.publisher(for: NSWorkspace.sessionDidResignActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isSessionInactive = true
                self?.applySettings()
            }
            .store(in: &cancellables)

        workspaceNC.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isSessionInactive = false
                self?.applySettings(refreshEnvironment: true)
                self?.triggerObstacleScanNow()
            }
            .store(in: &cancellables)

        // Screen lock / unlock notifications via DistributedNotificationCenter
        let distNC = DistributedNotificationCenter.default()
        let lockToken = distNC.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLocked = true
                self?.applySettings()
            }
        }
        let unlockToken = distNC.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLocked = false
                self?.applySettings(refreshEnvironment: true)
                self?.triggerObstacleScanNow()
            }
        }
        distributedObservers = [lockToken, unlockToken]

        // Event-driven window/space updates so Reading Focus and fullscreen detection react immediately
        let windowChangeEvents: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification
        ]
        workspaceNC.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.avalanchesMutedUntil = ProcessInfo.processInfo.systemUptime + 1.5
            }
            .store(in: &cancellables)
        for name in windowChangeEvents {
            workspaceNC.publisher(for: name)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    guard OverlayActivityPolicy.shouldRunBackgroundWork(self.globalActivityInputs) else { return }
                    self.refreshOcclusionStates()
                    self.triggerObstacleScanNow()
                }
                .store(in: &cancellables)
        }

        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.shutdown()
            }
            .store(in: &cancellables)
    }

    func shutdown() {
        stopAllTimersAndMonitors()
        let distNC = DistributedNotificationCenter.default()
        for token in distributedObservers {
            distNC.removeObserver(token)
        }
        distributedObservers.removeAll()
    }

    private func handleOcclusionChange(for window: NSWindow) {
        guard let displayID = overlaysByDisplay.first(where: { $0.value.window === window })?.key else {
            return
        }
        // Only track OS occlusion while the window is intentionally ordered on-screen
        if shouldOrderOutWindow(for: displayID) {
            return
        }
        let isVisible = window.occlusionState.contains(.visible)
        let changed: Bool
        if isVisible {
            changed = occludedDisplays.remove(displayID) != nil
        } else {
            changed = occludedDisplays.insert(displayID).inserted
        }
        if changed {
            applySettings()
            if isVisible {
                triggerObstacleScanNow()
            }
        }
    }

    private func refreshOcclusionStates() {
        var changed = false
        for (displayID, overlay) in overlaysByDisplay {
            if shouldOrderOutWindow(for: displayID) { continue }
            let isVisible = overlay.window.occlusionState.contains(.visible)
            if isVisible {
                if occludedDisplays.remove(displayID) != nil { changed = true }
            } else {
                if occludedDisplays.insert(displayID).inserted { changed = true }
            }
        }
        if changed {
            applySettings()
        }
    }

    private func stopAllTimersAndMonitors() {
        idleObstacleTimer?.invalidate()
        idleObstacleTimer = nil
        comfortTimer?.invalidate()
        comfortTimer = nil
        fullscreenCheckTimer?.invalidate()
        fullscreenCheckTimer = nil
        removeDragEventMonitor()
    }

    private func installDragEventMonitorIfNeeded() {
        guard dragEventMonitor == nil else { return }
        // Passive global drag monitor accelerates obstacle scanning ONLY while dragging a window (throttled to ~10 Hz)
        dragEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            let now = CACurrentMediaTime()
            let isMouseUp = (event.type == .leftMouseUp)
            Task { @MainActor [weak self] in
                guard let self, self.hasAnyRenderingDisplay, self.needsObstacleScan else { return }
                if isMouseUp {
                    guard self.dragInProgress else {
                        self.scheduleScanAfterClick()
                        return
                    }
                    self.dragInProgress = false
                    if self.settings.desktopFoldersEnabled && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" {
                        self.lastFinderScanDate = .distantPast
                    }
                    self.triggerObstacleScanNow()
                    return
                }
                self.dragInProgress = true
                guard now - self.lastDragDispatchTime >= 0.10 else { return }
                self.lastDragDispatchTime = now
                self.triggerObstacleScanNow()
            }
        }
    }

    /// A click may have closed or minimized a window. Look once its animation is over instead of
    /// leaving the snow hanging in the air until the next periodic scan.
    private func scheduleScanAfterClick() {
        guard !clickScanScheduled else { return }
        clickScanScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.clickScanScheduled = false
            if self.hasAnyRenderingDisplay && self.needsObstacleScan {
                self.triggerObstacleScanNow()
            }
        }
    }

    private func removeDragEventMonitor() {
        dragInProgress = false
        if let monitor = dragEventMonitor {
            NSEvent.removeMonitor(monitor)
            dragEventMonitor = nil
        }
    }

    private func syncTimersAndMonitors() {
        let backgroundAllowed = OverlayActivityPolicy.shouldRunBackgroundWork(globalActivityInputs)
        guard backgroundAllowed else {
            stopAllTimersAndMonitors()
            return
        }

        let renderingActive = hasAnyRenderingDisplay
        let shouldScanObstacles = renderingActive && needsObstacleScan

        if shouldScanObstacles {
            if settings.readingFocusEnabled || settings.windowTopsEnabled || settings.desktopFoldersEnabled {
                installDragEventMonitorIfNeeded()
            } else {
                removeDragEventMonitor()
            }
            if idleObstacleTimer == nil {
                // Low-frequency fallback window check with tolerance for macOS timer coalescing
                let timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.triggerObstacleScanNow()
                    }
                }
                timer.tolerance = 0.5
                idleObstacleTimer = timer
            }
        } else {
            idleObstacleTimer?.invalidate()
            idleObstacleTimer = nil
            removeDragEventMonitor()
        }

        // Only poll for comfort changes when actively rendering AND Auto-Comfort is turned on
        if renderingActive && settings.autoComfortEnabled {
            if comfortTimer == nil {
                let timer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.applySettings(refreshEnvironment: true)
                    }
                }
                timer.tolerance = 10.0
                comfortTimer = timer
            }
        } else {
            comfortTimer?.invalidate()
            comfortTimer = nil
        }

        // When the regular obstacle timer is off (e.g. Fireflies without Reading Focus, or while a borderless
        // fullscreen app already suppresses rendering), keep a lightweight check so entering and exiting fullscreen pauses/resumes snow.
        if OverlayActivityPolicy.shouldPollFullscreen(
            backgroundAllowed: backgroundAllowed,
            hasObstacleTimer: idleObstacleTimer != nil,
            renderingActive: renderingActive,
            hasFullscreenDisplays: !fullscreenDisplays.isEmpty
        ) {
            if fullscreenCheckTimer == nil {
                let timer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.triggerObstacleScanNow()
                    }
                }
                timer.tolerance = 0.8
                fullscreenCheckTimer = timer
            }
        } else {
            fullscreenCheckTimer?.invalidate()
            fullscreenCheckTimer = nil
        }
    }

    private func setupOverlays() {
        let screens = NSScreen.screens
        var activeDisplayIDs: Set<CGDirectDisplayID> = []
        var firstInitError: String?

        for (index, screen) in screens.enumerated() {
            let displayID = Self.displayID(for: screen, fallbackIndex: index)
            activeDisplayIDs.insert(displayID)

            if let existing = overlaysByDisplay[displayID] {
                existing.window.setFrame(screen.frame, display: true)
                existing.mtkView.frame = CGRect(origin: .zero, size: screen.frame.size)
                existing.renderer.syncNativeDrawableSize(for: screen)
                let level = resolvedWindowLevel()
                if existing.window.level != level {
                    existing.window.level = level
                }
                if !shouldOrderOutWindow(for: displayID) {
                    existing.window.orderFrontRegardless()
                }
                continue
            }

            let window = NSWindow(
                contentRect: CGRect(origin: .zero, size: screen.frame.size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )

            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.level = resolvedWindowLevel()
            // Exclude .fullScreenAuxiliary so macOS automatically keeps native Fullscreen Spaces clean & occluded (0% CPU)
            window.collectionBehavior = [
                .canJoinAllSpaces,
                .stationary,
                .ignoresCycle
            ]
            window.isReleasedWhenClosed = false

            let mtkView = MTKView(frame: CGRect(origin: .zero, size: screen.frame.size))
            mtkView.autoresizingMask = [.width, .height]
            mtkView.wantsLayer = true
            mtkView.layer?.isOpaque = false
            mtkView.layer?.backgroundColor = NSColor.clear.cgColor

            do {
                let renderer = try SnowRenderer(mtkView: mtkView)
                renderer.syncNativeDrawableSize(for: screen)
                renderer.onDidPauseAfterClear = { [weak self] in
                    guard let self, let overlay = self.overlaysByDisplay[displayID] else { return }
                    if self.shouldOrderOutWindow(for: displayID) && overlay.window.isVisible {
                        overlay.window.orderOut(nil)
                    }
                    if OverlayActivityPolicy.shouldClearObstaclesNow(
                        backgroundAllowed: OverlayActivityPolicy.shouldRunBackgroundWork(self.globalActivityInputs),
                        rendererIsDrawingScene: overlay.renderer.isDrawingScene
                    ) {
                        overlay.renderer.updateObstacles([])
                        if !self.overlaysByDisplay.values.contains(where: { $0.renderer.isDrawingScene }),
                           self.trackedObstacleCount != 0 {
                            self.trackedObstacleCount = 0
                        }
                    }
                }
                window.contentView = mtkView
                window.setFrame(screen.frame, display: true)
                if !shouldOrderOutWindow(for: displayID) {
                    window.orderFrontRegardless()
                }
                overlaysByDisplay[displayID] = DisplayOverlay(
                    displayID: displayID,
                    window: window,
                    mtkView: mtkView,
                    renderer: renderer
                )
                let nextSource = renderer.shaderLoadSource.rawValue
                if shaderSourceLabel != nextSource {
                    shaderSourceLabel = nextSource
                }
            } catch {
                let message = error.localizedDescription
                NSLog("AliSnow: Renderer initialization failed: \(message)")
                if firstInitError == nil {
                    firstInitError = message
                }
                window.close()
            }
        }

        if rendererErrorMessage != firstInitError {
            rendererErrorMessage = firstInitError
        }

        // Remove overlays only for displays that were actually disconnected
        let disconnectedIDs = Set(overlaysByDisplay.keys).subtracting(activeDisplayIDs)
        for displayID in disconnectedIDs {
            fullscreenDisplays.remove(displayID)
            occludedDisplays.remove(displayID)
            if let removed = overlaysByDisplay.removeValue(forKey: displayID) {
                removed.window.orderOut(nil)
                removed.window.close()
            }
        }

        applySettings()
    }

    private static func displayID(for screen: NSScreen, fallbackIndex: Int) -> CGDirectDisplayID {
        if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return CGDirectDisplayID(number.uint32Value)
        }
        return CGDirectDisplayID(fallbackIndex + 1)
    }

    private func resolvedWindowLevel() -> NSWindow.Level {
        if settings.overlayAboveWindows {
            // Let the system composite the real Dock and its magnified icons over the weather.
            return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
        }
        return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    }

    private func comfortEnvironment(forceRefresh: Bool) -> ComfortEnvironment {
        let includeBrightness = settings.autoComfortEnabled
        let now = ProcessInfo.processInfo.systemUptime
        if !forceRefresh,
           let cached = cachedComfortEnvironment,
           cachedComfortIncludesBrightness == includeBrightness,
           now - lastComfortEnvironmentRefresh < Self.comfortEnvironmentMaxAge {
            return cached
        }
        let env = ComfortPolicy.currentEnvironment(includeDisplayBrightness: includeBrightness)
        cachedComfortEnvironment = env
        cachedComfortIncludesBrightness = includeBrightness
        lastComfortEnvironmentRefresh = now
        return env
    }

    private func applySettings(refreshEnvironment: Bool = false) {
        syncTimersAndMonitors()
        let level = resolvedWindowLevel()
        let env = comfortEnvironment(forceRefresh: refreshEnvironment)
        let effectiveComfort = ComfortPolicy.evaluate(
            comfortModeEnabled: settings.comfortModeEnabled,
            userEyeComfort: settings.eyeComfort,
            autoComfortEnabled: settings.autoComfortEnabled,
            environment: env
        )

        if activeComfortReasons != effectiveComfort.activeReasons {
            activeComfortReasons = effectiveComfort.activeReasons
        }
        if abs(effectiveEyeComfort - effectiveComfort.eyeComfort) > 0.0005 {
            effectiveEyeComfort = effectiveComfort.eyeComfort
        }

        for (displayID, overlay) in overlaysByDisplay {
            let inputs = activityInputs(for: displayID)
            let shouldRender = OverlayActivityPolicy.shouldRender(inputs)
            let orderOut = shouldOrderOutWindow(for: displayID)

            if overlay.window.level != level {
                overlay.window.level = level
            }

            if !orderOut && !overlay.window.isVisible {
                overlay.window.orderFrontRegardless()
            }

            let renderer = overlay.renderer
            renderer.requestWeatherMode(settings.weatherMode)
            renderer.cursorInteractionEnabled = settings.cursorInteraction
            renderer.windowTopsEnabled = settings.windowTopsEnabled
            renderer.accumulationEnabled = settings.accumulationEnabled
            renderer.eyeComfort = Float(effectiveComfort.eyeComfort)
            renderer.contrastSoftness = Float(effectiveComfort.contrastSoftness)
            renderer.motionScale = Float(effectiveComfort.motionScale)
            renderer.allowLightning = effectiveComfort.allowLightning
            renderer.autoSantaEnabled = settings.autoSantaEnabled
            renderer.cursorSnowflakeEnabled = settings.cursorSnowflakeEnabled
            renderer.newYearCursorEnabled = settings.newYearCursorEnabled
            renderer.cursorTrailEnabled = settings.cursorTrailEnabled
            renderer.readingFocusStrength = settings.readingFocusEnabled ? 1.0 : 0.0
            renderer.intensityMultiplier = effectiveComfort.intensityMultiplier
            renderer.intensity = settings.intensity
            renderer.windStrength = Float(settings.windStrength)
            renderer.adaptiveFrameRateEnabled = settings.adaptiveFrameRateEnabled
            renderer.updateTargetFPS(settings.targetFPS, autoThrottleLowPower: settings.autoThrottleLowPower)
            // Only the user's own switch fades out. Lock, sleep and fullscreen must hide the overlay at once.
            renderer.fadesOutWhenStopped = !settings.isActive
            renderer.isSnowing = shouldRender

            if OverlayActivityPolicy.shouldOrderOutImmediately(
                inputs: inputs,
                orderOut: orderOut,
                rendererAlreadyPaused: overlay.mtkView.isPaused,
                windowVisible: overlay.window.isVisible
            ) {
                renderer.cancelPendingClearAndPause()
                if overlay.window.isVisible {
                    overlay.window.orderOut(nil)
                }
            }
        }

        // Every display uses the same settings; max() keeps readouts stable regardless of dictionary order.
        let nextParticleCount = overlaysByDisplay.values.map { $0.renderer.activeParticlesReadout }.max() ?? 0
        if activeParticleCount != nextParticleCount {
            activeParticleCount = nextParticleCount
        }
        let nextEffectiveFPS = overlaysByDisplay.values.map { $0.renderer.effectiveFPSReadout }.max() ?? settings.targetFPS
        if effectiveFPS != nextEffectiveFPS {
            effectiveFPS = nextEffectiveFPS
        }
    }

    private func triggerObstacleScanNow() {
        if isScanInFlight {
            scanRequestedWhileBusy = true
            return
        }

        let backgroundAllowed = OverlayActivityPolicy.shouldRunBackgroundWork(globalActivityInputs)
        guard backgroundAllowed else {
            for overlay in overlaysByDisplay.values where OverlayActivityPolicy.shouldClearObstaclesNow(
                backgroundAllowed: false,
                rendererIsDrawingScene: overlay.renderer.isDrawingScene
            ) {
                overlay.renderer.updateObstacles([])
            }
            if !overlaysByDisplay.values.contains(where: { $0.renderer.isDrawingScene }), trackedObstacleCount != 0 {
                trackedObstacleCount = 0
            }
            return
        }

        let needsAccumulationScan = settings.accumulationEnabled
            && settings.weatherMode.supportsAccumulation
        let needsReadingFocusScan = settings.readingFocusEnabled
        let includeFolders = needsAccumulationScan && settings.desktopFoldersEnabled
        // Folders need the window list too: windows in front of them must hide their snow.
        let includeWindows = (needsAccumulationScan && (settings.windowTopsEnabled || settings.desktopFoldersEnabled))
            || needsReadingFocusScan
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 900
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if needsAccumulationScan && (dockApp == nil || dockApp?.isTerminated == true) {
            dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        }
        let dockPID = needsAccumulationScan ? dockApp?.processIdentifier : nil
        let now = ProcessInfo.processInfo.systemUptime
        let refreshDock = dockPID != nil && now - lastDockCheck >= 2
        if refreshDock { lastDockCheck = now }
        let previousDock = cachedAXDockPanel
        let shouldRefreshFinderIcons = includeFolders && Date().timeIntervalSince(lastFinderScanDate) >= 8.0
        if shouldRefreshFinderIcons { lastFinderScanDate = Date() }
        let existingFinderIcons = cachedFinderIcons

        let scanTargets: [(displayID: CGDirectDisplayID, snapshot: ScreenDisplaySnapshot)] = overlaysByDisplay.values.map { overlay in
            let frame = overlay.window.screen?.frame ?? overlay.window.frame
            let scale = overlay.window.screen?.backingScaleFactor ?? overlay.window.backingScaleFactor
            return (
                displayID: overlay.displayID,
                snapshot: ScreenDisplaySnapshot(
                    screenFrame: frame,
                    primaryScreenHeight: primaryHeight,
                    backingScale: scale
                )
            )
        }

        isScanInFlight = true
        scanQueue.async { [weak self] in
            let snapshot = DesktopObstacleScanner.scanWindows(ownProcessID: ownPID, dockPID: dockPID)
            let visibleWindows = snapshot.windows
            var panels = snapshot.dockPanels
            let displays = scanTargets.map(\.snapshot)
            let hasShelf = panels.contains { frame in displays.contains { DockPanel.obstacle(for: frame, on: $0) != nil } }
            let axPanel: CGRect?
            if hasShelf || dockPID == nil {
                axPanel = nil
            } else if refreshDock, let dockPID {
                axPanel = DesktopObstacleScanner.visibleAXDockPanel(pid: dockPID, displays: displays)
            } else {
                axPanel = previousDock
            }
            if let axPanel { panels.append(axPanel) }
            let folderRects: [DesktopIcon] = shouldRefreshFinderIcons
                ? DesktopObstacleScanner.scanFinderDesktopIcons()
                : existingFinderIcons

            var nextFullscreenDisplays: Set<CGDirectDisplayID> = []
            var scanned: [(CGDirectDisplayID, [TrackedObstacle])] = []
            scanned.reserveCapacity(scanTargets.count)

            for target in scanTargets {
                if DesktopObstacleScanner.isScreenCoveredByFullscreenWindow(
                    windows: visibleWindows,
                    screenQuartzRect: target.snapshot.quartzRect,
                    fullscreenBackdrops: snapshot.fullscreenBackdrops
                ) {
                    nextFullscreenDisplays.insert(target.displayID)
                    scanned.append((target.displayID, []))
                    continue
                }

                let dock = panels.lazy.compactMap { DockPanel.obstacle(for: $0, on: target.snapshot) }.first
                if includeFolders || includeWindows || dock != nil {
                    let rects = DesktopObstacleScanner.scanObstacles(
                        for: target.snapshot,
                        includeDesktopFolders: includeFolders,
                        includeWindowTops: includeWindows,
                        ownProcessID: ownPID,
                        cachedFolderRects: folderRects,
                        cachedWindows: visibleWindows,
                        dock: dock
                    )
                    scanned.append((target.displayID, rects))
                } else {
                    scanned.append((target.displayID, []))
                }
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isScanInFlight = false
                self.cachedAXDockPanel = axPanel
                if shouldRefreshFinderIcons {
                    self.cachedFinderIcons = folderRects
                }
                if self.scanRequestedWhileBusy {
                    self.scanRequestedWhileBusy = false
                    self.triggerObstacleScanNow()
                }
                guard OverlayActivityPolicy.shouldRunBackgroundWork(self.globalActivityInputs) else {
                    return
                }

                let fullscreenChanged = (self.fullscreenDisplays != nextFullscreenDisplays)
                if fullscreenChanged {
                    self.fullscreenDisplays = nextFullscreenDisplays
                    self.applySettings()
                }

                let canAccumulate = self.settings.accumulationEnabled && self.settings.weatherMode.supportsAccumulation
                guard needsAccumulationScan == canAccumulate,
                      includeFolders == (canAccumulate && self.settings.desktopFoldersEnabled),
                      includeWindows == ((canAccumulate && (self.settings.windowTopsEnabled || self.settings.desktopFoldersEnabled))
                        || self.settings.readingFocusEnabled)
                else { return }

                let muted = ProcessInfo.processInfo.systemUptime < self.avalanchesMutedUntil
                var total = 0
                for (displayID, rects) in scanned {
                    self.overlaysByDisplay[displayID]?.renderer.updateObstacles(rects, avalanches: !muted)
                    total += rects.filter { $0.rect.weight > 0 }.count
                }
                if self.trackedObstacleCount != total {
                    self.trackedObstacleCount = total
                }
            }
        }
    }
}

/// Lightweight AppKit status bar & popover host.
/// Avoids SwiftUI MenuBarExtra's status-item replicant appearance feedback loop and detaches HUD/Settings SwiftUI trees while closed.
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate, NSWindowDelegate {
    private let settings: AppSettings
    private let overlayManager: SnowOverlayManager
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var settingsWindow: NSWindow?
    private var cancellables: Set<AnyCancellable> = []
    private var lastSymbolName: String = ""

    init(settings: AppSettings, overlayManager: SnowOverlayManager) {
        self.settings = settings
        self.overlayManager = overlayManager
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        popover.behavior = .transient
        popover.animates = false
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.delegate = self

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.toolTip = "AliSnow"
        }

        updateStatusIcon()

        Publishers.CombineLatest(settings.$isActive, settings.$weatherMode)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.updateStatusIcon()
            }
            .store(in: &cancellables)
    }

    private func updateStatusIcon() {
        let symbolName = settings.isActive ? settings.weatherMode.menuBarSymbol : "snowflake.slash"
        guard symbolName != lastSymbolName else { return }
        lastSymbolName = symbolName
        guard let button = statusItem.button else { return }
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AliSnow")
        image?.isTemplate = true
        button.image = image
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
            return
        }
        guard let button = statusItem.button else { return }
        let rootView = MenuBarHUDView(
            settings: settings,
            overlayManager: overlayManager,
            onOpenSettings: { [weak self] in
                self?.openSettingsWindow()
            }
        )
        let hostingController = NSHostingController(rootView: rootView)
        popover.contentViewController = hostingController
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        // Release the SwiftUI view graph when the HUD is closed so background state changes cost 0 SwiftUI work
        popover.contentViewController = nil
    }

    func openSettingsWindow() {
        if popover.isShown {
            popover.performClose(nil)
        }
        if let existing = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let hostingController = NSHostingController(
            rootView: SettingsView(settings: settings, overlayManager: overlayManager)
        )
        let window = NSWindow(contentViewController: hostingController)
        window.title = String(localized: "AliSnow Settings")
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.delegate = self
        if !window.setFrameUsingName("settings") {
            window.center()
        }
        window.setFrameAutosaveName("settings")
        settingsWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === settingsWindow {
            settingsWindow?.contentViewController = nil
            settingsWindow = nil
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var settings: AppSettings?
    private var overlayManager: SnowOverlayManager?
    private var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let appSettings = AppSettings()
        let manager = SnowOverlayManager(settings: appSettings)
        let controller = StatusBarController(settings: appSettings, overlayManager: manager)
        self.settings = appSettings
        self.overlayManager = manager
        self.statusBarController = controller
    }

    func applicationWillTerminate(_ notification: Notification) {
        overlayManager?.shutdown()
    }
}

@main
struct AliSnowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
