import AppKit
import ApplicationServices
import CoreGraphics
import simd

struct ObstacleRect: Equatable, Sendable {
    /// Bounds in Metal pixel coordinates (origin top-left of the screen): x, y, width, height
    var bounds: SIMD4<Float>
    /// 0 = window top edge, 1 = Finder desktop icon, 2 = system Dock
    var kind: Float
    /// Smooth presence weight (0..1) for fade-in/out without jumping
    var weight: Float = 1.0
    var capBins: UInt32 = 1
    /// Stacking position: smaller is closer to the viewer. Snow never shows through a window in front of it.
    var zOrder: Float = 0

    static let desktopZOrder: Float = 1000
}

struct TrackedObstacle: Equatable, Sendable {
    var id: UInt64
    var rect: ObstacleRect
}

enum ObstacleDislodgementEvent: Equatable, Sendable {
    case disappeared(id: UInt64, bounds: SIMD4<Float>)
    case movedRapidly(id: UInt64, bounds: SIMD4<Float>, velocityHint: SIMD2<Float>)
}

/// Pure per-frame obstacle interpolator so Reading Focus & snow caps glide smoothly when windows move or close,
/// while reporting exact window-close and window-shake events for falling snow physics.
struct ObstacleInterpolator: Sendable {
    struct Entry: Equatable, Sendable {
        var id: UInt64
        var current: ObstacleRect
        var target: ObstacleRect
        var active: Bool
    }

    private(set) var entries: [Entry] = []
    private(set) var isSettled: Bool = true
    let maxCount: Int

    init(maxCount: Int = DesktopObstacleScanner.maxObstacles) {
        self.maxCount = maxCount
    }

    @discardableResult
    mutating func updateTargets(_ incoming: [TrackedObstacle], rapidMoveThresholdPx: Float = 36.0) -> [ObstacleDislodgementEvent] {
        let incomingCount = min(incoming.count, maxCount)
        if entries.count == incomingCount {
            var identical = true
            for i in 0..<incomingCount {
                if !entries[i].active || entries[i].id != incoming[i].id || entries[i].target != incoming[i].rect {
                    identical = false
                    break
                }
            }
            if identical {
                return []
            }
        }

        var events: [ObstacleDislodgementEvent] = []
        var incomingByID: [UInt64: ObstacleRect] = Dictionary(minimumCapacity: incomingCount)
        for item in incoming.prefix(maxCount) {
            incomingByID[item.id] = item.rect
        }

        let previousCount = entries.count
        entries.removeAll { $0.current.kind == DockPanel.kind && incomingByID[$0.id] == nil }
        var changed = entries.count != previousCount

        // Update existing entries or mark missing ones for smooth fade-out
        for i in entries.indices {
            let id = entries[i].id
            let wasActive = entries[i].active
            if let nextRect = incomingByID.removeValue(forKey: id) {
                let oldBounds = entries[i].target.bounds
                let dx = nextRect.bounds.x - oldBounds.x
                let dy = nextRect.bounds.y - oldBounds.y
                let moveDist = abs(dx) + abs(dy)
                if nextRect.kind == DockPanel.kind {
                    // The system moves its shelf as a unit. Never slide a snow cap across the desktop.
                    entries[i].current.bounds = nextRect.bounds
                } else if wasActive && moveDist >= rapidMoveThresholdPx {
                    events.append(.movedRapidly(id: id, bounds: entries[i].current.bounds, velocityHint: SIMD2<Float>(dx, dy)))
                }
                if entries[i].target != nextRect || !wasActive {
                    entries[i].target = nextRect
                    entries[i].active = true
                    changed = true
                }
            } else {
                if wasActive {
                    events.append(.disappeared(id: id, bounds: entries[i].current.bounds))
                    changed = true
                }
                entries[i].active = false
                entries[i].target.weight = 0.0
            }
        }

        // Append newly discovered obstacles starting with low weight for smooth fade-in
        for item in incoming.prefix(maxCount) where incomingByID[item.id] != nil {
            guard entries.count < maxCount else { break }
            var initial = item.rect
            initial.weight = 0.05
            entries.append(Entry(id: item.id, current: initial, target: item.rect, active: true))
            changed = true
        }

        if changed {
            isSettled = false
        }
        return events
    }

    mutating func stepInPlace(deltaTime dt: Float) {
        let clampedDT = max(0.0001, min(dt, 0.05))
        let posFactor = 1.0 - exp(-22.0 * clampedDT)
        let weightFactor = 1.0 - exp(-12.0 * clampedDT)

        var allSettled = true
        var idx = 0
        while idx < entries.count {
            let boundsDelta = entries[idx].target.bounds - entries[idx].current.bounds
            let maxBoundsDiff = max(max(abs(boundsDelta.x), abs(boundsDelta.y)), max(abs(boundsDelta.z), abs(boundsDelta.w)))
            if maxBoundsDiff < 0.35 {
                entries[idx].current.bounds = entries[idx].target.bounds
            } else {
                entries[idx].current.bounds = simd_mix(
                    entries[idx].current.bounds,
                    entries[idx].target.bounds,
                    SIMD4<Float>(repeating: posFactor)
                )
                allSettled = false
            }

            entries[idx].current.kind = entries[idx].target.kind
            entries[idx].current.zOrder = entries[idx].target.zOrder
            let targetWeight: Float = entries[idx].active ? entries[idx].target.weight : 0.0
            let weightDiff = targetWeight - entries[idx].current.weight
            if abs(weightDiff) < 0.008 {
                entries[idx].current.weight = targetWeight
            } else {
                entries[idx].current.weight += weightDiff * weightFactor
                allSettled = false
            }

            if !entries[idx].active && entries[idx].current.weight < 0.015 {
                entries.remove(at: idx)
                allSettled = false
            } else {
                idx += 1
            }
        }

        isSettled = allSettled
    }

    mutating func step(deltaTime dt: Float) -> [ObstacleRect] {
        stepInPlace(deltaTime: dt)
        return entries.prefix(maxCount).map(\.current)
    }
}

struct DesktopIcon: Equatable, Sendable {
    let id: UInt64
    let surface: CGRect

    init(frame: CGRect, identity: String?, isImage: Bool) {
        // Image bounds already describe the artwork. Other AX items include a selection cell.
        let inset = isImage ? 0 : frame.width * 0.14
        surface = CGRect(x: frame.minX + inset, y: frame.minY + (isImage ? 0 : 4),
                         width: frame.width - 2 * inset, height: frame.height * 0.65)
        var hash = Hasher()
        if let identity, !identity.isEmpty {
            hash.combine(identity)
        } else {
            hash.combine(frame.midX)
            hash.combine(frame.midY)
        }
        id = UInt64(truncatingIfNeeded: hash.finalize()) | (1 << 63)
    }
}

struct VisibleWindowInfo: Equatable, Sendable {
    let windowID: UInt64
    let rect: CGRect
    let ownerName: String
}

struct ScreenDisplaySnapshot: Sendable {
    let screenFrame: CGRect
    let primaryScreenHeight: CGFloat
    let backingScale: CGFloat

    var quartzRect: CGRect {
        CGRect(
            x: screenFrame.origin.x,
            y: primaryScreenHeight - screenFrame.maxY,
            width: screenFrame.width,
            height: screenFrame.height
        )
    }
}

enum DockPanel {
    static let kind: Float = 2

    // Input frames are global Quartz points. Only the shelf on the owning display is a ledge.
    static func obstacle(for frame: CGRect, on display: ScreenDisplaySnapshot) -> TrackedObstacle? {
        let screen = display.quartzRect
        guard frame.width.isFinite, frame.height.isFinite,
              screen.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
        let rect = frame.intersection(screen)
        let edge: UInt64
        let tolerance: CGFloat = 16
        if frame.width > frame.height {
            guard rect.height >= 8, frame.height <= screen.height * 0.35,
                  screen.maxY - rect.maxY <= tolerance else { return nil }
            edge = 0
        } else {
            guard rect.width >= 8, frame.width <= screen.width * 0.35 else { return nil }
            if rect.minX - screen.minX <= tolerance { edge = 1 }
            else if screen.maxX - rect.maxX <= tolerance { edge = 2 }
            else { return nil }
        }
        let scale = Float(display.backingScale)
        let bounds = SIMD4<Float>(Float(rect.minX - screen.minX), Float(rect.minY - screen.minY),
                                  Float(rect.width), Float(rect.height)) * scale
        return TrackedObstacle(id: (1 << 62) | edge, rect: ObstacleRect(bounds: bounds, kind: kind, zOrder: -1))
    }
}

struct DesktopWindowsSnapshot: Sendable {
    var windows: [VisibleWindowInfo] = []
    var dockPanels: [CGRect] = []
    var fullscreenBackdrops: [CGRect] = []
}

enum DesktopObstacleScanner {
    static let maxObstacles = 64
    static let maxWindowsPerDisplay = 24
    private static let maxScannedWindows = 128

    private static let ignoredOwners: Set<String> = [
        "Window Server",
        "Dock",
        "Control Center",
        "Notification Center",
        "Wallpaper",
        "WallpaperAgent",
        "WindowManager",
        "loginwindow"
    ]

    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    static func promptForAccessibilityPermission() {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey: kCFBooleanTrue as Any] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func scanObstacles(
        for snapshot: ScreenDisplaySnapshot,
        includeDesktopFolders: Bool,
        includeWindowTops: Bool,
        ownProcessID: pid_t,
        cachedFolderRects: [DesktopIcon]? = nil,
        cachedWindows: [VisibleWindowInfo]? = nil,
        dock: TrackedObstacle? = nil
    ) -> [TrackedObstacle] {
        var results: [TrackedObstacle] = []
        results.reserveCapacity(maxObstacles)
        if let dock { results.append(dock) }

        // Screen bounds in global top-left Quartz coordinates
        let screenQuartzRect = snapshot.quartzRect

        if includeDesktopFolders {
            let folderRects = cachedFolderRects ?? scanFinderDesktopIcons()
            for icon in folderRects where results.count < maxObstacles {
                if let local = convertQuartzRectToMetalPixels(
                    quartzRect: icon.surface,
                    screenQuartzRect: screenQuartzRect,
                    scale: snapshot.backingScale,
                    isDesktopIcon: true
                ) {
                    results.append(TrackedObstacle(id: icon.id, rect: ObstacleRect(
                        bounds: local, kind: 1.0, weight: 1.0, zOrder: ObstacleRect.desktopZOrder)))
                }
            }
        }

        if includeWindowTops {
            let windowItems = cachedWindows ?? scanWindows(ownProcessID: ownProcessID).windows
            var addedWindows = 0
            // Windows arrive in front-to-back z-order. A completely hidden window stays tracked with zero weight:
            // it gets no ledge or Reading Focus, and is not mistaken for a window that was just closed.
            var occludingFrames: [CGRect] = []
            occludingFrames.reserveCapacity(min(windowItems.count, maxWindowsPerDisplay))
            for item in windowItems where results.count < maxObstacles && addedWindows < maxWindowsPerDisplay {
                let clipped = item.rect.intersection(screenQuartzRect)
                guard !clipped.isNull, clipped.width >= 24, clipped.height >= 20 else { continue }
                let isHidden = occludingFrames.contains { $0.contains(clipped) }
                if !isHidden { occludingFrames.append(clipped) }
                if let local = convertQuartzRectToMetalPixels(
                    quartzRect: item.rect,
                    screenQuartzRect: screenQuartzRect,
                    scale: snapshot.backingScale
                ) {
                    results.append(TrackedObstacle(id: item.windowID, rect: ObstacleRect(
                        bounds: local, kind: 0.0, weight: isHidden ? 0 : 1, zOrder: Float(addedWindows))))
                    addedWindows += 1
                }
            }
        }

        return results
    }

    /// Detects whether a visible application window (native fullscreen space, video player, game, or presentation)
    /// completely covers the given display, including native Fullscreen Spaces on notched displays where the app
    /// window sits below the camera housing while WindowManager hosts a display-sized "Fullscreen Backdrop".
    static func isScreenCoveredByFullscreenWindow(
        windows: [VisibleWindowInfo],
        screenQuartzRect: CGRect,
        fullscreenBackdrops: [CGRect] = []
    ) -> Bool {
        guard screenQuartzRect.width > 1, screenQuartzRect.height > 1 else {
            return false
        }
        let hasDisplayBackdrop = fullscreenBackdrops.contains { backdrop in
            let intersection = backdrop.intersection(screenQuartzRect)
            return !intersection.isNull
                && intersection.width >= screenQuartzRect.width - 2.0
                && intersection.height >= screenQuartzRect.height - 2.0
        }
        for item in windows {
            if item.ownerName == "Finder" || ignoredOwners.contains(item.ownerName) {
                continue
            }
            let intersection = item.rect.intersection(screenQuartzRect)
            if intersection.isNull {
                continue
            }
            let coversWidth = intersection.width >= screenQuartzRect.width - 2.0
            let coversHeight = intersection.height >= screenQuartzRect.height - 2.0
            let coversTopEdge = item.rect.minY <= screenQuartzRect.minY + 2.0
            if coversWidth && coversHeight && coversTopEdge {
                return true
            }
            // Defense-in-depth for native Fullscreen Spaces (single or Split View, including notched
            // displays where the window starts below the camera housing): require both WindowManager's
            // Fullscreen Backdrop and a real app window spanning the display height on that screen.
            if hasDisplayBackdrop,
               intersection.width >= screenQuartzRect.width * 0.25,
               intersection.height >= screenQuartzRect.height - 64.0,
               item.rect.maxY >= screenQuartzRect.maxY - 2.0 {
                return true
            }
        }
        return false
    }

    static func scanFinderDesktopIcons() -> [DesktopIcon] {
        return fetchFinderDesktopIcons()
    }

    static func convertQuartzRectToMetalPixels(
        quartzRect: CGRect,
        screenQuartzRect: CGRect,
        scale: CGFloat,
        isDesktopIcon: Bool = false
    ) -> SIMD4<Float>? {
        let clipped = quartzRect.intersection(screenQuartzRect)
        guard !clipped.isNull, clipped.width >= (isDesktopIcon ? 4 : 24), clipped.height >= (isDesktopIcon ? 1 : 20) else {
            return nil
        }

        // Ignore items touching the very top menu bar edge
        let localX = clipped.origin.x - screenQuartzRect.origin.x
        let localY = clipped.origin.y - screenQuartzRect.origin.y
        if isDesktopIcon {
            guard quartzRect.minY >= screenQuartzRect.minY else { return nil }
        } else if localY < 22 || localY > screenQuartzRect.height - 20 {
            return nil
        }

        return SIMD4<Float>(
            Float(localX * scale),
            Float(localY * scale),
            Float(clipped.width * scale),
            Float(clipped.height * scale)
        )
    }

    /// Collect both kinds of surfaces from the same WindowServer snapshot.
    static func scanWindows(ownProcessID: pid_t, dockPID: pid_t? = nil) -> DesktopWindowsSnapshot {
        // Omit .excludeDesktopElements so WindowManager's negative-layer "Fullscreen Backdrop"
        // (which marks native Fullscreen Spaces, including on notched MacBooks) stays visible.
        let options: CGWindowListOption = [.optionOnScreenOnly]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return DesktopWindowsSnapshot()
        }

        var snapshot = DesktopWindowsSnapshot()
        snapshot.windows.reserveCapacity(24)
        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
        // WindowManager hosts a display-sized "Fullscreen Backdrop" at desktopWindow + 1 on native
        // Fullscreen Spaces. Check layer + owner (not kCGWindowName, which macOS redacts without Screen Recording).
        let fullscreenBackdropLayer = Int(CGWindowLevelForKey(.desktopWindow)) + 1
        for info in infoList {
            guard let layer = info[kCGWindowLayer as String] as? Int else {
                continue
            }
            let owner = (info[kCGWindowOwnerName as String] as? String) ?? ""
            if layer < 0 {
                if layer == fullscreenBackdropLayer,
                   owner == "WindowManager",
                   let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                   let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) {
                    snapshot.fullscreenBackdrops.append(rect)
                }
                continue
            }
            guard layer == 0 || (dockPID != nil && layer == dockLayer) else {
                continue
            }
            if let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == ownProcessID {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.2 {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
            else {
                continue
            }
            if layer == dockLayer {
                if let dockPID, (info[kCGWindowOwnerPID as String] as? pid_t) == dockPID {
                    snapshot.dockPanels.append(rect)
                }
                continue
            }
            if ignoredOwners.contains(owner) || snapshot.windows.count >= maxScannedWindows { continue }
            if rect.width < 120 || rect.height < 60 {
                continue
            }
            // Skip full-screen backdrop windows (like Finder Desktop window)
            if rect.origin.y <= 1 && rect.height >= 850 && rect.width >= 1200 && owner == "Finder" {
                continue
            }
            let winNum = (info[kCGWindowNumber as String] as? NSNumber)?.uint64Value ?? UInt64(snapshot.windows.count + 1)
            snapshot.windows.append(VisibleWindowInfo(windowID: winNum, rect: rect, ownerName: owner))
        }
        return snapshot
    }

    /// Some systems expose a display-sized Dock host to Quartz. Ask for the actual AX list
    /// in that case and confirm that the Dock is visible at its location, including with auto-hide.
    static func visibleAXDockPanel(pid: pid_t, displays: [ScreenDisplaySnapshot]) -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &value) == .success,
              let children = value as? [AXUIElement],
              let list = children.first(where: { axRole(of: $0) == (kAXListRole as String) }) else { return nil }
        var frame = axFrame(of: list)
        if !displays.contains(where: { d in frame.flatMap { DockPanel.obstacle(for: $0, on: d) } != nil }) {
            // On some releases only the individual Dock items expose their geometry.
            guard AXUIElementCopyAttributeValue(list, kAXChildrenAttribute as CFString, &value) == .success,
                  let items = value as? [AXUIElement],
                  let first = items.first, let last = items.last,
                  let start = axFrame(of: first), let end = axFrame(of: last) else { return nil }
            frame = start.union(end)
        }
        guard let frame, displays.contains(where: { DockPanel.obstacle(for: frame, on: $0) != nil }) else { return nil }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(frame.midX), Float(frame.midY), &hit) == .success,
              let hit else { return nil }
        var hitPID: pid_t = 0
        return AXUIElementGetPid(hit, &hitPID) == .success && hitPID == pid ? frame : nil
    }

    /// Reads Finder Desktop icon bounding boxes via Accessibility API when granted.
    private static func fetchFinderDesktopIcons() -> [DesktopIcon] {
        guard AXIsProcessTrusted() else {
            return []
        }

        guard let finderApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.apple.finder"
        }) else {
            return []
        }

        let appElement = AXUIElementCreateApplication(finderApp.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.3)
        var windowsValue: CFTypeRef?
        let winResult = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsValue)
        var candidateRoots: [AXUIElement] = []

        // Finder's desktop container may appear as a child of the app element or inside AXScrollArea
        var childrenValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXChildrenAttribute as CFString, &childrenValue) == .success,
           let children = childrenValue as? [AXUIElement] {
            for child in children {
                if axRole(of: child) == (kAXScrollAreaRole as String) {
                    candidateRoots.append(child)
                }
            }
        }
        if winResult == .success, let windows = windowsValue as? [AXUIElement] {
            for window in windows {
                if (axSubrole(of: window) == "AXDesktopWindow" || axRole(of: window) == (kAXScrollAreaRole as String)),
                   !candidateRoots.contains(where: { CFEqual($0, window) }) {
                    candidateRoots.append(window)
                }
            }
        }

        var iconRects: [DesktopIcon] = []
        var visited = 0
        for root in candidateRoots {
            collectDesktopIcons(from: root, depth: 0, visited: &visited, into: &iconRects)
            if iconRects.count >= 40 {
                break
            }
        }
        return iconRects
    }

    private static func collectDesktopIcons(
        from element: AXUIElement,
        depth: Int,
        visited: inout Int,
        into results: inout [DesktopIcon]
    ) {
        if depth > 7 || visited >= 300 || results.count >= 40 {
            return
        }
        visited += 1

        let role = axRole(of: element)
        let isImage = role == (kAXImageRole as String)
        let isItem = isImage || role == "AXIcon" || role == "AXButton" || role == "AXCell" || role == "AXGroup"
        if isItem, let rect = axFrame(of: element),
           rect.width >= 16, rect.width <= 256, rect.height >= 16, rect.height <= 256 {
            var urlValue: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &urlValue)
            let identity = (urlValue as? URL)?.absoluteString ?? axTitle(of: element)
            // An unnamed group may wrap several icons on a nearly empty desktop.
            if role != "AXGroup" || identity?.isEmpty == false {
                let icon = DesktopIcon(frame: rect, identity: identity, isImage: isImage)
                if !results.contains(where: { $0.id == icon.id || $0.surface == icon.surface }) {
                    results.append(icon)
                }
                return
            }
        }

        var childrenValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenValue) == .success,
              let children = childrenValue as? [AXUIElement]
        else {
            return
        }

        for child in children {
            collectDesktopIcons(from: child, depth: depth + 1, visited: &visited, into: &results)
            if results.count >= 40 {
                break
            }
        }
    }

    private static func axRole(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func axSubrole(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func axTitle(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func axFrame(of element: AXUIElement) -> CGRect? {
        var posValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let posCF = posValue, CFGetTypeID(posCF) == AXValueGetTypeID(),
              let sizeCF = sizeValue, CFGetTypeID(sizeCF) == AXValueGetTypeID()
        else {
            return nil
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        let posAX = unsafeDowncast(posCF, to: AXValue.self)
        let sizeAX = unsafeDowncast(sizeCF, to: AXValue.self)
        guard AXValueGetValue(posAX, .cgPoint, &origin),
              AXValueGetValue(sizeAX, .cgSize, &size)
        else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }
}
