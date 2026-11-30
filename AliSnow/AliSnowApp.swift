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

    @Published private(set) var trackedObstacleCount: Int = 0
    @Published private(set) var activeParticleCount: Int = 0
    @Published private(set) var activeComfortReasons: [String] = []
    @Published private(set) var effectiveEyeComfort: Double = 0.35
    @Published private(set) var rendererErrorMessage: String?
    @Published private(set) var shaderSourceLabel: String = "Metal"

    private let settings: AppSettings
    private let scanQueue = DispatchQueue(label: "com.alisnow.obstacle-scanner", qos: .utility)
    private var overlaysByDisplay: [CGDirectDisplayID: DisplayOverlay] = [:]
    private var cancellables: Set<AnyCancellable> = []
    private var idleObstacleTimer: Timer?
    private var dragObstacleTimer: Timer?
    private var comfortTimer: Timer?
    private var isScanInFlight = false
    private var scanRequestedWhileBusy = false
    private var recentWindowDragUntil: Date = .distantPast
    private var lastDragDispatchTime: CFTimeInterval = 0
    private var cachedFinderIcons: [CGRect] = []
    private var lastFinderScanDate: Date = .distantPast
    private var dragEventMonitor: Any?

    init(settings: AppSettings) {
        self.settings = settings
        setupOverlays()
        bindSettingsAndSystemEvents()
    }

    func clearAccumulation() {
        for overlay in overlaysByDisplay.values {
            overlay.renderer.clearAccumulation(animated: true)
        }
    }

    func summonSanta() {
        if !settings.isActive {
            settings.isActive = true
        }
        for overlay in overlaysByDisplay.values {
            overlay.renderer.summonSanta()
        }
    }

    private func bindSettingsAndSystemEvents() {
        settings.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applySettings()
                    self?.triggerObstacleScanNow()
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
                self?.applySettings()
            }
            .store(in: &cancellables)

        let workspaceNC = NSWorkspace.shared.notificationCenter
        workspaceNC.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applySettings()
            }
            .store(in: &cancellables)

        // Event-driven window/space updates so Reading Focus tracks app switching & spaces immediately
        let windowChangeEvents: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification
        ]
        for name in windowChangeEvents {
            workspaceNC.publisher(for: name)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    self?.triggerObstacleScanNow()
                }
                .store(in: &cancellables)
        }

        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.shutdown()
            }
            .store(in: &cancellables)

        // Passive global drag monitor accelerates obstacle scanning ONLY while dragging a window (throttled to ~10 Hz)
        dragEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            let now = CACurrentMediaTime()
            let isMouseUp = (event.type == .leftMouseUp)
            Task { @MainActor [weak self] in
                guard let self, self.settings.isActive else { return }
                if isMouseUp {
                    self.recentWindowDragUntil = Date().addingTimeInterval(0.35)
                    self.lastFinderScanDate = .distantPast
                    self.triggerObstacleScanNow()
                    return
                }
                guard now - self.lastDragDispatchTime >= 0.10 else { return }
                self.lastDragDispatchTime = now
                self.recentWindowDragUntil = Date().addingTimeInterval(0.45)
                self.ensureDragTimerRunning()
                self.triggerObstacleScanNow()
            }
        }
    }

    private func shutdown() {
        idleObstacleTimer?.invalidate()
        idleObstacleTimer = nil
        dragObstacleTimer?.invalidate()
        dragObstacleTimer = nil
        comfortTimer?.invalidate()
        comfortTimer = nil
        if let monitor = dragEventMonitor {
            NSEvent.removeMonitor(monitor)
            dragEventMonitor = nil
        }
    }

    private func syncTimers() {
        guard settings.isActive else {
            idleObstacleTimer?.invalidate()
            idleObstacleTimer = nil
            dragObstacleTimer?.invalidate()
            dragObstacleTimer = nil
            comfortTimer?.invalidate()
            comfortTimer = nil
            return
        }
        guard idleObstacleTimer == nil else { return }
        // Low-frequency idle window check (1.5s) — real-time updates happen via NSWorkspace notifications & drag timer
        idleObstacleTimer?.invalidate()
        idleObstacleTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.triggerObstacleScanNow()
            }
        }

        // Re-evaluate night schedule & display brightness every 30 seconds
        comfortTimer?.invalidate()
        comfortTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applySettings()
            }
        }
    }

    private func ensureDragTimerRunning() {
        guard dragObstacleTimer == nil else { return }
        dragObstacleTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if Date() > self.recentWindowDragUntil {
                    self.dragObstacleTimer?.invalidate()
                    self.dragObstacleTimer = nil
                    return
                }
                self.triggerObstacleScanNow()
            }
        }
    }

    /// Reconciles overlay windows per CGDirectDisplayID so accumulated snowdrifts are preserved
    /// whenever screen parameters update without disconnecting that display.
    private func setupOverlays() {
        let screens = NSScreen.screens
        var activeDisplayIDs: Set<CGDirectDisplayID> = []

        for (index, screen) in screens.enumerated() {
            let displayID = Self.displayID(for: screen, fallbackIndex: index)
            activeDisplayIDs.insert(displayID)

            if let existing = overlaysByDisplay[displayID] {
                existing.window.setFrame(screen.frame, display: true)
                existing.mtkView.frame = CGRect(origin: .zero, size: screen.frame.size)
                existing.renderer.syncNativeDrawableSize(for: screen)
                existing.window.level = resolvedWindowLevel()
                existing.window.orderFrontRegardless()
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
            window.collectionBehavior = [
                .canJoinAllSpaces,
                .fullScreenAuxiliary,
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
                window.contentView = mtkView
                window.setFrame(screen.frame, display: true)
                window.orderFrontRegardless()
                overlaysByDisplay[displayID] = DisplayOverlay(
                    displayID: displayID,
                    window: window,
                    mtkView: mtkView,
                    renderer: renderer
                )
                shaderSourceLabel = renderer.shaderLoadSource.rawValue
                rendererErrorMessage = nil
            } catch {
                let message = error.localizedDescription
                NSLog("AliSnow: Renderer initialization failed: \(message)")
                rendererErrorMessage = message
                window.close()
            }
        }

        // Remove overlays only for displays that were actually disconnected
        let disconnectedIDs = Set(overlaysByDisplay.keys).subtracting(activeDisplayIDs)
        for displayID in disconnectedIDs {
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
            return .statusBar
        }
        return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    }

    private func applySettings() {
        syncTimers()
        let level = resolvedWindowLevel()
        let env = ComfortPolicy.currentEnvironment()
        let effectiveComfort = ComfortPolicy.evaluate(
            comfortModeEnabled: settings.comfortModeEnabled,
            userEyeComfort: settings.eyeComfort,
            autoComfortEnabled: settings.autoComfortEnabled,
            environment: env
        )

        activeComfortReasons = effectiveComfort.activeReasons
        effectiveEyeComfort = effectiveComfort.eyeComfort

        for overlay in overlaysByDisplay.values {
            if overlay.window.level != level {
                overlay.window.level = level
            }

            let renderer = overlay.renderer
            renderer.weatherMode = settings.weatherMode
            renderer.isSnowing = settings.isActive
            renderer.cursorInteractionEnabled = settings.cursorInteraction
            renderer.windowTopsEnabled = settings.windowTopsEnabled
            renderer.accumulationEnabled = settings.accumulationEnabled
            renderer.eyeComfort = Float(effectiveComfort.eyeComfort)
            renderer.contrastSoftness = Float(effectiveComfort.contrastSoftness)
            renderer.motionScale = Float(effectiveComfort.motionScale)
            renderer.allowLightning = effectiveComfort.allowLightning
            renderer.autoSantaEnabled = settings.autoSantaEnabled
            renderer.readingFocusStrength = settings.readingFocusEnabled ? 1.0 : 0.0
            renderer.intensityMultiplier = effectiveComfort.intensityMultiplier
            renderer.intensity = settings.intensity
            renderer.windStrength = Float(settings.windStrength)
            renderer.updateTargetFPS(settings.targetFPS, autoThrottleLowPower: settings.autoThrottleLowPower)
        }

        activeParticleCount = overlaysByDisplay.values.first?.renderer.activeParticlesReadout ?? 0
    }

    private func triggerObstacleScanNow() {
        if isScanInFlight {
            scanRequestedWhileBusy = true
            return
        }

        let needsAccumulationScan = settings.accumulationEnabled
            && settings.weatherMode.supportsAccumulation
            && (settings.desktopFoldersEnabled || settings.windowTopsEnabled)
        let needsReadingFocusScan = settings.readingFocusEnabled
        let shouldScan = settings.isActive && (needsAccumulationScan || needsReadingFocusScan)

        guard shouldScan else {
            for overlay in overlaysByDisplay.values {
                overlay.renderer.updateObstacles([])
            }
            trackedObstacleCount = 0
            return
        }

        let includeFolders = needsAccumulationScan && settings.desktopFoldersEnabled
        let includeWindows = (needsAccumulationScan && settings.windowTopsEnabled) || needsReadingFocusScan
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 900
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let shouldRefreshFinderIcons = includeFolders && Date().timeIntervalSince(lastFinderScanDate) >= 8.0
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
            let folderRects: [CGRect] = shouldRefreshFinderIcons
                ? DesktopObstacleScanner.scanFinderDesktopIcons()
                : existingFinderIcons

            let scanned: [(CGDirectDisplayID, [TrackedObstacle])] = scanTargets.map { target in
                let rects = DesktopObstacleScanner.scanObstacles(
                    for: target.snapshot,
                    includeDesktopFolders: includeFolders,
                    includeWindowTops: includeWindows,
                    ownProcessID: ownPID,
                    cachedFolderRects: folderRects
                )
                return (target.displayID, rects)
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isScanInFlight = false
                if shouldRefreshFinderIcons {
                    self.cachedFinderIcons = folderRects
                    self.lastFinderScanDate = Date()
                }
                if self.scanRequestedWhileBusy {
                    self.scanRequestedWhileBusy = false
                    self.triggerObstacleScanNow()
                }
                let canAccumulate = self.settings.accumulationEnabled && self.settings.weatherMode.supportsAccumulation
                guard self.settings.isActive,
                      includeFolders == (canAccumulate && self.settings.desktopFoldersEnabled),
                      includeWindows == ((canAccumulate && self.settings.windowTopsEnabled) || self.settings.readingFocusEnabled)
                else { return }
                var total = 0
                for (displayID, rects) in scanned {
                    self.overlaysByDisplay[displayID]?.renderer.updateObstacles(rects)
                    total += rects.count
                }
                self.trackedObstacleCount = total
            }
        }
    }
}

@main
struct AliSnowApp: App {
    @StateObject private var settings: AppSettings
    @StateObject private var overlayManager: SnowOverlayManager

    init() {
        let appSettings = AppSettings()
        _settings = StateObject(wrappedValue: appSettings)
        _overlayManager = StateObject(wrappedValue: SnowOverlayManager(settings: appSettings))
    }

    var body: some Scene {
        MenuBarExtra(
            "AliSnow",
            systemImage: settings.isActive ? settings.weatherMode.menuBarSymbol : "snowflake.slash"
        ) {
            MenuBarHUDView(settings: settings, overlayManager: overlayManager)
        }
        .menuBarExtraStyle(.window)

        Window("AliSnow Settings", id: "settings") {
            SettingsView(settings: settings, overlayManager: overlayManager)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
    }
}
