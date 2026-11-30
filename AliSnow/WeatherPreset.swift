import Foundation
import ServiceManagement
import SwiftUI

enum AccumulationStyle {
    case snowdrift
    case splash
    case petals
    case leaves
    case none
}

enum WeatherMode: String, CaseIterable, Identifiable, Codable {
    case snow
    case blizzard
    case rain
    case storm
    case sakura
    case autumn
    case fireflies

    var id: String { rawValue }

    var shaderIndex: UInt32 {
        switch self {
        case .snow: return 0
        case .blizzard: return 1
        case .rain: return 2
        case .storm: return 3
        case .sakura: return 4
        case .autumn: return 5
        case .fireflies: return 6
        }
    }

    var title: String {
        switch self {
        case .snow: return String(localized: "Snow")
        case .blizzard: return String(localized: "Blizzard")
        case .rain: return String(localized: "Rain")
        case .storm: return String(localized: "Storm")
        case .sakura: return String(localized: "Sakura")
        case .autumn: return String(localized: "Autumn")
        case .fireflies: return String(localized: "Fireflies")
        }
    }

    var subtitle: String {
        switch self {
        case .snow: return String(localized: "Cozy snowfall & drifts")
        case .blizzard: return String(localized: "Heavy wind gusts")
        case .rain: return String(localized: "Umbrella cursor & splashes")
        case .storm: return String(localized: "Downpour & lightning")
        case .sakura: return String(localized: "Floating cherry petals")
        case .autumn: return String(localized: "Warm falling leaves")
        case .fireflies: return String(localized: "Dreamy night glow")
        }
    }

    var symbolName: String {
        switch self {
        case .snow: return "snowflake"
        case .blizzard: return "wind.snow"
        case .rain: return "cloud.rain.fill"
        case .storm: return "cloud.bolt.rain.fill"
        case .sakura: return "camera.macro"
        case .autumn: return "leaf.fill"
        case .fireflies: return "sparkles"
        }
    }

    var menuBarSymbol: String {
        switch self {
        case .snow: return "snowflake"
        case .blizzard: return "wind.snow"
        case .rain: return "cloud.rain"
        case .storm: return "cloud.bolt.rain"
        case .sakura: return "camera.macro"
        case .autumn: return "leaf"
        case .fireflies: return "sparkles"
        }
    }

    var accentColor: Color {
        switch self {
        case .snow: return Color(red: 0.62, green: 0.84, blue: 1.0)
        case .blizzard: return Color(red: 0.50, green: 0.78, blue: 0.98)
        case .rain: return Color(red: 0.36, green: 0.68, blue: 0.98)
        case .storm: return Color(red: 0.56, green: 0.52, blue: 1.0)
        case .sakura: return Color(red: 1.0, green: 0.66, blue: 0.80)
        case .autumn: return Color(red: 0.98, green: 0.58, blue: 0.24)
        case .fireflies: return Color(red: 0.96, green: 0.86, blue: 0.38)
        }
    }

    var secondaryColor: Color {
        switch self {
        case .snow: return Color(red: 0.32, green: 0.52, blue: 0.78)
        case .blizzard: return Color(red: 0.24, green: 0.44, blue: 0.72)
        case .rain: return Color(red: 0.16, green: 0.34, blue: 0.62)
        case .storm: return Color(red: 0.24, green: 0.22, blue: 0.52)
        case .sakura: return Color(red: 0.82, green: 0.38, blue: 0.58)
        case .autumn: return Color(red: 0.74, green: 0.26, blue: 0.16)
        case .fireflies: return Color(red: 0.34, green: 0.72, blue: 0.48)
        }
    }

    var defaultIntensity: Double {
        switch self {
        case .snow: return 0.60
        case .blizzard: return 0.92
        case .rain: return 0.68
        case .storm: return 0.95
        case .sakura: return 0.45
        case .autumn: return 0.40
        case .fireflies: return 0.35
        }
    }

    var defaultWind: Double {
        switch self {
        case .snow: return 0.20
        case .blizzard: return 1.45
        case .rain: return 0.35
        case .storm: return 0.95
        case .sakura: return 0.55
        case .autumn: return 0.45
        case .fireflies: return 0.05
        }
    }

    var accumulationStyle: AccumulationStyle {
        switch self {
        case .snow, .blizzard: return .snowdrift
        case .rain, .storm: return .splash
        case .sakura: return .petals
        case .autumn: return .leaves
        case .fireflies: return .none
        }
    }

    var supportsAccumulation: Bool {
        accumulationStyle != .none
    }

    var vehicleKind: WeatherVehicleKind {
        switch self {
        case .snow, .blizzard: return .santaSnowplow
        case .sakura: return .sakuraKeiTruck
        case .autumn: return .autumnLeafTruck
        case .rain, .storm: return .rainTaxi
        case .fireflies: return .firefliesCamper
        }
    }

    var vehicleTitle: String {
        switch vehicleKind {
        case .santaSnowplow: return String(localized: "Santa")
        case .sakuraKeiTruck: return String(localized: "Kei Truck")
        case .autumnLeafTruck: return String(localized: "Sweeper")
        case .rainTaxi: return String(localized: "Taxi")
        case .firefliesCamper: return String(localized: "Camper")
        }
    }

    var vehicleSendButtonTitle: String {
        switch vehicleKind {
        case .santaSnowplow: return String(localized: "Send Santa")
        case .sakuraKeiTruck: return String(localized: "Send Kei Truck")
        case .autumnLeafTruck: return String(localized: "Send Sweeper")
        case .rainTaxi: return String(localized: "Send Taxi")
        case .firefliesCamper: return String(localized: "Send Camper")
        }
    }

    var vehicleHelpText: String {
        switch vehicleKind {
        case .santaSnowplow: return String(localized: "Send Santa's snowplow truck across the bottom of the screen")
        case .sakuraKeiTruck: return String(localized: "Send a Japanese sakura kei truck across the bottom of the screen")
        case .autumnLeafTruck: return String(localized: "Send an orange leaf-sweeper truck across the bottom of the screen")
        case .rainTaxi: return String(localized: "Send a yellow city taxi splashing across the bottom of the screen")
        case .firefliesCamper: return String(localized: "Send a cozy night camper van cruising across the bottom of the screen")
        }
    }

    var vehicleSymbolName: String {
        switch vehicleKind {
        case .santaSnowplow: return "car.side.fill"
        case .sakuraKeiTruck: return "truck.box.fill"
        case .autumnLeafTruck: return "truck.box.fill"
        case .rainTaxi: return "car.side.fill"
        case .firefliesCamper: return "bus.fill"
        }
    }

    var vehicleAccentColor: Color {
        switch vehicleKind {
        case .santaSnowplow: return Color(red: 1.0, green: 0.42, blue: 0.40)
        case .sakuraKeiTruck: return Color(red: 1.0, green: 0.66, blue: 0.80)
        case .autumnLeafTruck: return Color(red: 0.99, green: 0.60, blue: 0.22)
        case .rainTaxi: return Color(red: 1.0, green: 0.84, blue: 0.24)
        case .firefliesCamper: return Color(red: 0.46, green: 0.86, blue: 0.72)
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    private enum Keys {
        static let weatherMode = "AliSnow.weatherMode"
        static let isActive = "AliSnow.isActive"
        static let intensity = "AliSnow.intensity"
        static let windStrength = "AliSnow.windStrength"
        static let cursorInteraction = "AliSnow.cursorInteraction"
        static let accumulationEnabled = "AliSnow.accumulationEnabled"
        static let desktopFoldersEnabled = "AliSnow.desktopFoldersEnabled"
        static let windowTopsEnabled = "AliSnow.windowTopsEnabled"
        static let targetFPS = "AliSnow.targetFPS"
        static let autoThrottleLowPower = "AliSnow.autoThrottleLowPower"
        static let overlayAboveWindows = "AliSnow.overlayAboveWindows"
        static let comfortModeEnabled = "AliSnow.comfortModeEnabled"
        static let eyeComfort = "AliSnow.eyeComfort"
        static let readingFocusEnabled = "AliSnow.readingFocusEnabled"
        static let autoComfortEnabled = "AliSnow.autoComfortEnabled"
        static let autoSantaEnabled = "AliSnow.autoSantaEnabled"
    }

    private let defaults: UserDefaults

    @Published var weatherMode: WeatherMode {
        didSet { defaults.set(weatherMode.rawValue, forKey: Keys.weatherMode) }
    }
    @Published var isActive: Bool {
        didSet { defaults.set(isActive, forKey: Keys.isActive) }
    }
    @Published var intensity: Double {
        didSet { defaults.set(intensity, forKey: Keys.intensity) }
    }
    @Published var windStrength: Double {
        didSet { defaults.set(windStrength, forKey: Keys.windStrength) }
    }
    @Published var cursorInteraction: Bool {
        didSet { defaults.set(cursorInteraction, forKey: Keys.cursorInteraction) }
    }
    @Published var accumulationEnabled: Bool {
        didSet { defaults.set(accumulationEnabled, forKey: Keys.accumulationEnabled) }
    }
    @Published var desktopFoldersEnabled: Bool {
        didSet { defaults.set(desktopFoldersEnabled, forKey: Keys.desktopFoldersEnabled) }
    }
    @Published var windowTopsEnabled: Bool {
        didSet { defaults.set(windowTopsEnabled, forKey: Keys.windowTopsEnabled) }
    }
    @Published var targetFPS: Int {
        didSet { defaults.set(targetFPS, forKey: Keys.targetFPS) }
    }
    @Published var autoThrottleLowPower: Bool {
        didSet { defaults.set(autoThrottleLowPower, forKey: Keys.autoThrottleLowPower) }
    }
    @Published var overlayAboveWindows: Bool {
        didSet { defaults.set(overlayAboveWindows, forKey: Keys.overlayAboveWindows) }
    }
    @Published var comfortModeEnabled: Bool {
        didSet { defaults.set(comfortModeEnabled, forKey: Keys.comfortModeEnabled) }
    }
    @Published var eyeComfort: Double {
        didSet { defaults.set(eyeComfort, forKey: Keys.eyeComfort) }
    }
    @Published var readingFocusEnabled: Bool {
        didSet { defaults.set(readingFocusEnabled, forKey: Keys.readingFocusEnabled) }
    }
    @Published var autoComfortEnabled: Bool {
        didSet { defaults.set(autoComfortEnabled, forKey: Keys.autoComfortEnabled) }
    }
    @Published var autoSantaEnabled: Bool {
        didSet { defaults.set(autoSantaEnabled, forKey: Keys.autoSantaEnabled) }
    }
    @Published var launchAtLogin: Bool {
        didSet { updateLaunchAtLogin(launchAtLogin) }
    }

    init(defaults: UserDefaults = .standard, syncLaunchAtLogin: Bool = true) {
        self.defaults = defaults
        let savedMode = defaults.string(forKey: Keys.weatherMode).flatMap(WeatherMode.init(rawValue:)) ?? .snow
        self.weatherMode = savedMode
        self.isActive = defaults.object(forKey: Keys.isActive) as? Bool ?? true
        self.intensity = defaults.object(forKey: Keys.intensity) as? Double ?? savedMode.defaultIntensity
        self.windStrength = defaults.object(forKey: Keys.windStrength) as? Double ?? savedMode.defaultWind
        self.cursorInteraction = defaults.object(forKey: Keys.cursorInteraction) as? Bool ?? true
        self.accumulationEnabled = defaults.object(forKey: Keys.accumulationEnabled) as? Bool ?? true
        self.desktopFoldersEnabled = defaults.object(forKey: Keys.desktopFoldersEnabled) as? Bool ?? true
        self.windowTopsEnabled = defaults.object(forKey: Keys.windowTopsEnabled) as? Bool ?? true
        self.targetFPS = defaults.object(forKey: Keys.targetFPS) as? Int ?? 60
        self.autoThrottleLowPower = defaults.object(forKey: Keys.autoThrottleLowPower) as? Bool ?? true
        self.overlayAboveWindows = defaults.object(forKey: Keys.overlayAboveWindows) as? Bool ?? true
        self.comfortModeEnabled = defaults.object(forKey: Keys.comfortModeEnabled) as? Bool ?? true
        self.eyeComfort = defaults.object(forKey: Keys.eyeComfort) as? Double ?? 0.35
        self.readingFocusEnabled = defaults.object(forKey: Keys.readingFocusEnabled) as? Bool ?? true
        self.autoComfortEnabled = defaults.object(forKey: Keys.autoComfortEnabled) as? Bool ?? true
        self.autoSantaEnabled = defaults.object(forKey: Keys.autoSantaEnabled) as? Bool ?? true
        self.launchAtLogin = syncLaunchAtLogin ? (SMAppService.mainApp.status == .enabled) : false
    }

    func selectMode(_ mode: WeatherMode) {
        guard mode != weatherMode else { return }
        defaults.set([intensity, windStrength], forKey: presetKey(weatherMode))
        let preset = defaults.array(forKey: presetKey(mode)) as? [Double]
        weatherMode = mode
        if let preset, preset.count == 2 {
            intensity = preset[0]
            windStrength = preset[1]
        } else {
            resetCurrentPreset()
        }
    }

    private func presetKey(_ mode: WeatherMode) -> String {
        "AliSnow.preset.\(mode.rawValue)"
    }

    func resetCurrentPreset() {
        intensity = weatherMode.defaultIntensity
        windStrength = weatherMode.defaultWind
    }

    func resetDefaults() {
        for mode in WeatherMode.allCases {
            defaults.removeObject(forKey: presetKey(mode))
        }
        weatherMode = .snow
        resetCurrentPreset()
        isActive = true
        cursorInteraction = true
        accumulationEnabled = true
        desktopFoldersEnabled = true
        windowTopsEnabled = true
        targetFPS = 60
        autoThrottleLowPower = true
        overlayAboveWindows = true
        comfortModeEnabled = true
        eyeComfort = 0.35
        readingFocusEnabled = true
        autoComfortEnabled = true
        autoSantaEnabled = true
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
        } catch {
            NSLog("AliSnow: Launch at login update failed: \(error)")
        }
    }
}
