import AppKit
import ApplicationServices
import CoreGraphics
import simd

struct ObstacleRect: Equatable, Sendable {
    /// Bounds in Metal pixel coordinates (origin top-left of the screen): x, y, width, height
    var bounds: SIMD4<Float>
    /// 0 = window top edge, 1 = Finder desktop folder/icon
    var kind: Float
    /// Smooth presence weight (0..1) for fade-in/out without jumping
    var weight: Float = 1.0
    var padding2: Float = 0
    var padding3: Float = 0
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

        var changed = false

        // Update existing entries or mark missing ones for smooth fade-out
        for i in entries.indices {
            let id = entries[i].id
            let wasActive = entries[i].active
            if let nextRect = incomingByID.removeValue(forKey: id) {
                let oldBounds = entries[i].target.bounds
                let dx = nextRect.bounds.x - oldBounds.x
                let dy = nextRect.bounds.y - oldBounds.y
                let moveDist = abs(dx) + abs(dy)
                if wasActive && moveDist >= rapidMoveThresholdPx {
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

enum DesktopObstacleScanner {
    static let maxObstacles = 64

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
        cachedFolderRects: [CGRect]? = nil,
        cachedWindows: [VisibleWindowInfo]? = nil
    ) -> [TrackedObstacle] {
        var results: [TrackedObstacle] = []
        results.reserveCapacity(maxObstacles)

        // Screen bounds in global top-left Quartz coordinates
        let screenQuartzRect = snapshot.quartzRect

        if includeDesktopFolders {
            let folderRects = cachedFolderRects ?? scanFinderDesktopIcons()
            for (index, quartzRect) in folderRects.enumerated() where results.count < maxObstacles {
                if let local = convertQuartzRectToMetalPixels(
                    quartzRect: quartzRect,
                    screenQuartzRect: screenQuartzRect,
                    scale: snapshot.backingScale
                ) {
                    let folderID = 0x8000_0000_0000_0000 | UInt64(index)
                    results.append(TrackedObstacle(id: folderID, rect: ObstacleRect(bounds: local, kind: 1.0, weight: 1.0)))
                }
            }
        }

        if includeWindowTops {
            let windowItems = cachedWindows ?? scanVisibleWindowsSnapshot(ownProcessID: ownProcessID)
            for item in windowItems where results.count < maxObstacles {
                if let local = convertQuartzRectToMetalPixels(
                    quartzRect: item.rect,
                    screenQuartzRect: screenQuartzRect,
                    scale: snapshot.backingScale
                ) {
                    results.append(TrackedObstacle(id: item.windowID, rect: ObstacleRect(bounds: local, kind: 0.0, weight: 1.0)))
                }
            }
        }

        return results
    }

    /// Detects whether a visible application window (native fullscreen space, video player, game, or presentation)
    /// completely covers the given display, including the top menu-bar strip.
    static func isScreenCoveredByFullscreenWindow(
        windows: [VisibleWindowInfo],
        screenQuartzRect: CGRect
    ) -> Bool {
        guard screenQuartzRect.width > 1, screenQuartzRect.height > 1 else {
            return false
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
        }
        return false
    }

    static func scanFinderDesktopIcons() -> [CGRect] {
        return fetchFinderDesktopIcons()
    }

    static func convertQuartzRectToMetalPixels(
        quartzRect: CGRect,
        screenQuartzRect: CGRect,
        scale: CGFloat
    ) -> SIMD4<Float>? {
        let clipped = quartzRect.intersection(screenQuartzRect)
        guard !clipped.isNull, clipped.width >= 24, clipped.height >= 20 else {
            return nil
        }

        // Ignore items touching the very top menu bar edge
        let localX = clipped.origin.x - screenQuartzRect.origin.x
        let localY = clipped.origin.y - screenQuartzRect.origin.y
        if localY < 26 || localY > screenQuartzRect.height - 20 {
            return nil
        }

        return SIMD4<Float>(
            Float(localX * scale),
            Float(localY * scale),
            Float(clipped.width * scale),
            Float(clipped.height * scale)
        )
    }

    /// Reads visible normal-layer app windows once using CoreGraphics (requires zero permissions).
    static func scanVisibleWindowsSnapshot(ownProcessID: pid_t) -> [VisibleWindowInfo] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var items: [VisibleWindowInfo] = []
        items.reserveCapacity(24)
        for info in infoList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else {
                continue
            }
            if let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == ownProcessID {
                continue
            }
            let owner = (info[kCGWindowOwnerName as String] as? String) ?? ""
            if ignoredOwners.contains(owner) {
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
            if rect.width < 120 || rect.height < 60 {
                continue
            }
            // Skip full-screen backdrop windows (like Finder Desktop window)
            if rect.origin.y <= 1 && rect.height >= 850 && rect.width >= 1200 && owner == "Finder" {
                continue
            }
            let winNum = (info[kCGWindowNumber as String] as? NSNumber)?.uint64Value ?? UInt64(items.count + 1)
            items.append(VisibleWindowInfo(windowID: winNum, rect: rect, ownerName: owner))
            if items.count >= 24 {
                break
            }
        }
        return items
    }

    /// Reads Finder Desktop icon bounding boxes via Accessibility API when granted.
    private static func fetchFinderDesktopIcons() -> [CGRect] {
        guard AXIsProcessTrusted() else {
            return []
        }

        guard let finderApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.apple.finder"
        }) else {
            return []
        }

        let appElement = AXUIElementCreateApplication(finderApp.processIdentifier)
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
                if axSubrole(of: window) == "AXDesktopWindow" || axTitle(of: window)?.isEmpty == true {
                    candidateRoots.append(window)
                }
            }
        }

        var iconRects: [CGRect] = []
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
        into results: inout [CGRect]
    ) {
        if depth > 4 || visited > 300 || results.count >= 40 {
            return
        }
        visited += 1

        let role = axRole(of: element)
        if role == (kAXGroupRole as String) || role == "AXIcon" || role == (kAXImageRole as String) {
            if let rect = axFrame(of: element),
               rect.width >= 32 && rect.width <= 180 && rect.height >= 32 && rect.height <= 180 {
                // Tighten top surface slightly to match the visual folder icon inside the selection cell
                let capRect = CGRect(
                    x: rect.origin.x + rect.width * 0.14,
                    y: rect.origin.y + 4,
                    width: rect.width * 0.72,
                    height: rect.height * 0.65
                )
                results.append(capRect)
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
